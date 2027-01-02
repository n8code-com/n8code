#!/usr/bin/env node
/**
 * N8code workspace event broker.
 *
 * Runs inside the workspace as the `dev` user. One broker per workspace
 * watches the workspace tree (including project `.git` directories) and serves
 * batched Server-Sent Events on loopback HTTP. Desktop reaches it over an SSH
 * direct-tcpip forward; the browser workbench goes through the control plane's
 * `/api/workspaces/:id/events` relay.
 *
 * Commands are line-oriented and print one JSON object on stdout:
 *   version, health, ensure, serve, watch, stream
 */
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import http from "node:http"
import crypto from "node:crypto"
import { spawn } from "node:child_process"

const VERSION = "1.0.0"
const WORKSPACE_ROOT = path.resolve(
  process.env.N8CODE_WORKSPACE_ROOT || path.join(os.homedir(), "workspace"),
)
const STATE_DIR = path.resolve(
  process.env.N8CODE_EVENTS_STATE_DIR || path.join(os.homedir(), ".n8code"),
)
const LOG_FILE = path.join(STATE_DIR, "events.log")
const HOST = "127.0.0.1"
const PORT = parsePort(process.env.N8CODE_EVENTS_PORT, 47831)
// Batch window: fs.watch emits several events for one save (temp file, rename,
// write). 120 ms coalesces them without feeling laggy.
const BATCH_MS = 120
const MAX_BATCH_CHANGES = 400
const MAX_WALK_FILES = 20_000
const POLL_MS = 15_000
const KEEPALIVE_MS = 15_000
// Stop shortly after the last workbench closes so idle RAM returns to zero.
const IDLE_SHUTDOWN_MS = parseDuration(
  process.env.N8CODE_EVENTS_IDLE_MS,
  30_000,
  5_000,
)
const MAX_SSE_BUFFER = 1_000_000
const METRICS_INTERVAL_MS = parseDuration(
  process.env.N8CODE_EVENTS_METRICS_MS,
  1_500,
  250,
)
const FIRST_METRICS_DELAY_MS = Math.min(300, METRICS_INTERVAL_MS)
/* ------------------------------------------------------------------ */
/* Utilities                                                           */
/* ------------------------------------------------------------------ */

function parsePort(value, fallback) {
  const parsed = Number(value)
  if (!Number.isInteger(parsed) || parsed < 1 || parsed > 65535) return fallback
  return parsed
}

function parseDuration(value, fallback, min) {
  const parsed = Number(value)
  if (!Number.isFinite(parsed)) return fallback
  return Math.max(min, Math.round(parsed))
}

function log(message) {
  process.stdout.write(`[n8code-events] ${message}\n`)
}

function logError(error) {
  const message = error instanceof Error ? error.message : String(error)
  process.stderr.write(`[n8code-events] ${message}\n`)
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function parseArgs(argv) {
  const result = { _: [] }
  for (const arg of argv) {
    if (!arg) continue
    if (arg.startsWith("--")) {
      result[arg.slice(2)] = true
    } else {
      result._.push(arg)
    }
  }
  return result
}

/** GET a JSON document from the broker; resolves null on any failure. */
function requestBroker(pathname, timeoutMs = 800, method = "GET") {
  return new Promise((resolve) => {
    let settled = false
    const finish = (value) => {
      if (settled) return
      settled = true
      resolve(value)
    }
    let request
    try {
      request = http.request(
        {
          host: HOST,
          port: PORT,
          path: pathname,
          method,
          timeout: timeoutMs,
        },
        (response) => {
          let body = ""
          response.setEncoding("utf8")
          response.on("data", (chunk) => {
            body += chunk
            if (body.length > MAX_SSE_BUFFER) {
              request.destroy()
              finish(null)
            }
          })
          response.on("end", () => {
            if (response.statusCode !== 200) {
              finish(null)
              return
            }
            try {
              finish(JSON.parse(body))
            } catch {
              finish(null)
            }
          })
          response.on("error", () => finish(null))
        },
      )
    } catch {
      finish(null)
      return
    }
    request.on("timeout", () => {
      request.destroy()
      finish(null)
    })
    request.on("error", () => finish(null))
    request.end()
  })
}

function fetchHealth(timeoutMs = 800) {
  return requestBroker("/health", timeoutMs)
}
/* ------------------------------------------------------------------ */
/* Watcher                                                             */
/* ------------------------------------------------------------------ */

/**
 * Paths that churn heavily without changing anything the Explorer decorations
 * or Git status care about. Filtering them before batching keeps npm installs
 * and Git object writes from causing directory re-list storms.
 */
function ignoredWatchPath(relative) {
  const segments = relative.split("/")
  for (const segment of segments) {
    if (segment.startsWith(".n8code-write-")) return true
    if (segment === "node_modules") return true
  }
  const gitIndex = segments.indexOf(".git")
  if (gitIndex !== -1) {
    const next = segments[gitIndex + 1]
    if (next === "objects" || next === "logs" || next === "hooks") return true
  }
  return false
}

/**
 * Watch the workspace recursively. Events are coalesced into small batches;
 * create/delete/rename batches are probed at flush time so clients get
 * `exists`/`dir` without a follow-up listing. Plain modify events skip the
 * stat syscall (the file exists at event time; a removal emits a rename event).
 */
function createWorkspaceWatcher(options) {
  const onChange = options.onChange
  const pending = new Map()
  const state = { degraded: false, mode: "watch" }
  let flushTimer = null
  let watcher = null
  let pollTimer = null
  let pollSnapshot = null
  let scanning = false
  let closed = false

  const enqueue = (rawPath, kind) => {
    if (closed) return
    const text = String(rawPath ?? "")
      .replace(/\\/g, "/")
      .replace(/^\.\/+/, "")
    if (!text || text.includes("\0")) return
    const candidate = path.isAbsolute(text)
      ? path.resolve(text)
      : path.resolve(WORKSPACE_ROOT, text)
    if (
      candidate !== WORKSPACE_ROOT &&
      !candidate.startsWith(WORKSPACE_ROOT + path.sep)
    ) {
      return
    }
    const relative = path
      .relative(WORKSPACE_ROOT, candidate)
      .split(path.sep)
      .join("/")
    if (!relative || ignoredWatchPath(relative)) return
    const previous = pending.get(relative)
    pending.set(
      relative,
      previous === "rename" || kind === "rename" ? "rename" : "change",
    )
    if (!flushTimer) {
      flushTimer = setTimeout(flush, BATCH_MS)
      flushTimer.unref?.()
    }
  }

  const flush = () => {
    flushTimer = null
    if (closed || pending.size === 0) return
    const entries = [...pending.entries()]
    pending.clear()
    const limited = entries.slice(0, MAX_BATCH_CHANGES)
    const truncated = entries.length > MAX_BATCH_CHANGES
    const changes = limited.map(([relative, kind]) => {
      if (kind === "change") {
        return { path: relative, kind, exists: true, dir: false }
      }
      let exists = false
      let dir = false
      try {
        const stat = fs.lstatSync(path.join(WORKSPACE_ROOT, relative))
        exists = true
        dir = stat.isDirectory()
      } catch {
        exists = false
      }
      return { path: relative, kind, exists, dir }
    })
    try {
      onChange({ changes, truncated })
    } catch (error) {
      logError(error)
    }
  }

  const stopWatch = () => {
    if (!watcher) return
    try {
      watcher.close()
    } catch {
      // Already closed.
    }
    watcher = null
  }

  const scan = () => {
    if (closed || scanning) return
    scanning = true
    try {
      const next = new Map()
      let count = 0
      const stack = [""]
      while (stack.length > 0 && count < MAX_WALK_FILES) {
        const relativeDir = stack.pop()
        const absoluteDir = relativeDir
          ? path.join(WORKSPACE_ROOT, relativeDir)
          : WORKSPACE_ROOT
        let entries
        try {
          entries = fs.readdirSync(absoluteDir, { withFileTypes: true })
        } catch {
          continue
        }
        for (const entry of entries) {
          if (count >= MAX_WALK_FILES) break
          if (entry.name.startsWith(".n8code-write-")) continue
          const relative = relativeDir
            ? `${relativeDir}/${entry.name}`
            : entry.name
          const absolute = path.join(absoluteDir, entry.name)
          let stat
          try {
            stat = fs.lstatSync(absolute)
          } catch {
            continue
          }
          if (stat.isSymbolicLink()) continue
          if (stat.isDirectory()) {
            stack.push(relative)
          } else if (stat.isFile()) {
            count += 1
            next.set(relative, `${stat.mtimeMs}:${stat.size}`)
          }
        }
      }
      if (pollSnapshot) {
        for (const [relative, signature] of next) {
          if (pollSnapshot.get(relative) !== signature) {
            enqueue(relative, "change")
          }
        }
        for (const relative of pollSnapshot.keys()) {
          if (!next.has(relative)) enqueue(relative, "rename")
        }
      }
      pollSnapshot = next
    } finally {
      scanning = false
    }
  }

  const startPolling = () => {
    if (pollTimer || closed) return
    state.degraded = true
    state.mode = "poll"
    log("falling back to scanning the workspace")
    try {
      scan()
    } catch (error) {
      logError(error)
    }
    pollTimer = setInterval(() => {
      try {
        scan()
      } catch (error) {
        logError(error)
      }
    }, POLL_MS)
    pollTimer.unref?.()
  }

  const startWatch = () => {
    try {
      watcher = fs.watch(
        WORKSPACE_ROOT,
        { recursive: true, persistent: true },
        (eventType, filename) => {
          if (closed) return
          if (filename === null || filename === undefined) {
            try {
              onChange({ changes: [], truncated: true })
            } catch (error) {
              logError(error)
            }
            return
          }
          enqueue(String(filename), eventType === "rename" ? "rename" : "change")
        },
      )
      watcher.on("error", (error) => {
        logError(error)
        stopWatch()
        startPolling()
      })
      state.degraded = false
      state.mode = "watch"
      log(`watching ${WORKSPACE_ROOT}`)
    } catch (error) {
      logError(error)
      startPolling()
    }
  }

  return {
    state,
    start() {
      if (closed) return
      startWatch()
    },
    close() {
      closed = true
      if (flushTimer) clearTimeout(flushTimer)
      flushTimer = null
      pending.clear()
      stopWatch()
      if (pollTimer) clearInterval(pollTimer)
      pollTimer = null
    },
  }
}
/* ------------------------------------------------------------------ */
/* Workspace metrics sampler (CPU / RAM / disk)                        */
/* ------------------------------------------------------------------ */

const CLOCK_TICKS = 100
const PAGE_SIZE_KB = 4
const PROCESS_LIMIT = 40
const DISK_EVERY_SAMPLES = 10

function readText(file) {
  try {
    return fs.readFileSync(file, "utf8")
  } catch {
    return null
  }
}

function loadUserNames() {
  const names = new Map()
  const passwd = readText("/etc/passwd") ?? ""
  for (const line of passwd.split("\n")) {
    const fields = line.split(":")
    const uid = Number(fields[2])
    if (fields[0] && Number.isInteger(uid)) names.set(uid, fields[0])
  }
  return names
}

const USER_NAMES = loadUserNames()

function userName(uid) {
  return USER_NAMES.get(uid) ?? String(uid)
}

function readCpuStats() {
  const rows = new Map()
  const text = readText("/proc/stat") ?? ""
  for (const line of text.split("\n")) {
    const fields = line.trim().split(/\s+/)
    const label = fields[0]
    if (!label || !/^cpu\d*$/.test(label)) continue
    rows.set(
      label,
      fields.slice(1).map((value) => Number(value) || 0),
    )
  }
  return rows
}

function readCpuModel() {
  const text = readText("/proc/cpuinfo") ?? ""
  for (const line of text.split("\n")) {
    const match = /^(?:model name|Hardware|Model)\s*:\s*(.*)$/.exec(line)
    if (!match) continue
    const model = match[1].trim()
    if (model) return model
  }
  return undefined
}

function cpuDelta(previous, current) {
  if (!previous || !current) {
    return { total: 1, idle: 1, user: 0, system: 0, iowait: 0 }
  }
  const delta = (index) => Math.max(0, (current[index] ?? 0) - (previous[index] ?? 0))
  const user = delta(0) + delta(1)
  const system = delta(2) + delta(5) + delta(6)
  const idle = delta(3)
  const iowait = delta(4)
  const steal = delta(7)
  const total = user + system + idle + iowait + steal
  if (total <= 0) return { total: 1, idle: 1, user: 0, system: 0, iowait: 0 }
  return { total, idle: idle + iowait, user, system, iowait }
}

function percent(part, total) {
  if (!Number.isFinite(part) || !Number.isFinite(total) || total <= 0) return 0
  return Math.round(Math.min(100, Math.max(0, (part / total) * 100)) * 10) / 10
}

function cpuMetrics(previous, current, model) {
  const cores =
    [...current.keys()].filter((label) => /^cpu\d+$/.test(label)).length || 1
  const overall = cpuDelta(previous.get("cpu"), current.get("cpu"))
  const coreUsagePct = []
  for (let index = 0; index < cores; index += 1) {
    const delta = cpuDelta(
      previous.get(`cpu${index}`),
      current.get(`cpu${index}`),
    )
    coreUsagePct.push(percent(delta.total - delta.idle, delta.total))
  }
  return {
    cores,
    ...(model ? { model } : {}),
    usagePct: percent(overall.total - overall.idle, overall.total),
    userPct: percent(overall.user, overall.total),
    systemPct: percent(overall.system, overall.total),
    iowaitPct: percent(overall.iowait, overall.total),
    idlePct: percent(overall.idle, overall.total),
    coreUsagePct,
  }
}

function readMeminfo() {
  const values = new Map()
  const text = readText("/proc/meminfo") ?? ""
  for (const line of text.split("\n")) {
    const match = /^([A-Za-z_()]+):\s+(\d+)/.exec(line)
    if (match) values.set(match[1], Number(match[2]))
  }
  return values
}

function memoryMetrics(meminfo) {
  const totalKb = meminfo.get("MemTotal") ?? 0
  const freeKb = meminfo.get("MemFree") ?? 0
  const availableKb =
    meminfo.get("MemAvailable") ??
    freeKb + (meminfo.get("Buffers") ?? 0) + (meminfo.get("Cached") ?? 0)
  const cachedKb = (meminfo.get("Cached") ?? 0) + (meminfo.get("SReclaimable") ?? 0)
  const swapTotalKb = meminfo.get("SwapTotal") ?? 0
  const swapFreeKb = meminfo.get("SwapFree") ?? 0
  return {
    totalKb,
    usedKb: Math.max(0, totalKb - availableKb),
    availableKb,
    cachedKb,
    freeKb,
    swapTotalKb,
    swapUsedKb: Math.max(0, swapTotalKb - swapFreeKb),
  }
}

function readInactiveFile(statText) {
  let inactive = 0
  for (const line of (statText ?? "").split("\n")) {
    const [key, value] = line.trim().split(/\s+/)
    if (
      (key === "inactive_file" || key === "total_inactive_file") &&
      value !== undefined
    ) {
      inactive = Math.max(inactive, Number(value) || 0)
    }
  }
  return inactive
}

function readCgroupMemory() {
  try {
    const currentRaw = readText("/sys/fs/cgroup/memory.current")
    if (currentRaw !== null) {
      const currentBytes = Number(currentRaw.trim()) || 0
      const maxRaw = (readText("/sys/fs/cgroup/memory.max") ?? "").trim()
      const limitBytes = maxRaw && maxRaw !== "max" ? Number(maxRaw) || 0 : 0
      const swapBytes = Number((readText("/sys/fs/cgroup/memory.swap.current") ?? "").trim()) || 0
      const inactiveBytes = readInactiveFile(readText("/sys/fs/cgroup/memory.stat"))
      return {
        workspaceUsedKb: Math.max(0, Math.round((currentBytes - inactiveBytes) / 1024)),
        workspaceCachedKb: Math.max(0, Math.round(inactiveBytes / 1024)),
        ...(limitBytes > 0 ? { workspaceLimitKb: Math.round(limitBytes / 1024) } : {}),
        workspaceSwapUsedKb: Math.max(0, Math.round(swapBytes / 1024)),
      }
    }
    const usageRaw = readText("/sys/fs/cgroup/memory/memory.usage_in_bytes")
    if (usageRaw !== null) {
      const usageBytes = Number(usageRaw.trim()) || 0
      const limitBytes =
        Number((readText("/sys/fs/cgroup/memory/memory.limit_in_bytes") ?? "").trim()) || 0
      const memswBytes =
        Number((readText("/sys/fs/cgroup/memory/memory.memsw.usage_in_bytes") ?? "").trim()) || 0
      const inactiveBytes = readInactiveFile(
        readText("/sys/fs/cgroup/memory/memory.stat"),
      )
      const unlimited = !(limitBytes > 0) || limitBytes >= 1e15
      return {
        workspaceUsedKb: Math.max(0, Math.round((usageBytes - inactiveBytes) / 1024)),
        workspaceCachedKb: Math.max(0, Math.round(inactiveBytes / 1024)),
        ...(!unlimited ? { workspaceLimitKb: Math.round(limitBytes / 1024) } : {}),
        workspaceSwapUsedKb: Math.max(
          0,
          Math.round((memswBytes > usageBytes ? memswBytes - usageBytes : 0) / 1024),
        ),
      }
    }
  } catch {
    // Older kernels or restricted containers may not expose cgroup memory.
  }
  return {}
}

function readDiskMetrics() {
  if (typeof fs.statfsSync !== "function") return undefined
  try {
    const stats = fs.statfsSync("/")
    const bsize = Number(stats.bsize)
    const blocks = Number(stats.blocks)
    const bfree = Number(stats.bfree)
    const bavail = Number(stats.bavail)
    const totalKb = Math.round((blocks * bsize) / 1024)
    if (!(totalKb > 0)) return undefined
    const usedKb = Math.round(((blocks - bfree) * bsize) / 1024)
    const availableKb = Math.round((bavail * bsize) / 1024)
    return {
      totalKb,
      usedKb,
      availableKb,
      usedPct: percent(usedKb, totalKb),
    }
  } catch {
    return undefined
  }
}

function readProcessSnapshot() {
  const rows = new Map()
  let names
  try {
    names = fs.readdirSync("/proc")
  } catch {
    return rows
  }
  for (const name of names) {
    if (!/^\d+$/.test(name)) continue
    const stat = readText(`/proc/${name}/stat`)
    if (!stat) continue
    const open = stat.indexOf("(")
    const close = stat.lastIndexOf(")")
    if (open === -1 || close === -1 || close < open) continue
    const comm = stat.slice(open + 1, close)
    const rest = stat.slice(close + 1).trim().split(/\s+/)
    if (rest.length < 22) continue
    rows.set(Number(name), {
      pid: Number(name),
      ppid: Number(rest[1]) || 0,
      state: rest[0] || "?",
      utime: Number(rest[11]) || 0,
      stime: Number(rest[12]) || 0,
      starttime: Number(rest[19]) || 0,
      rssPages: Number(rest[21]) || 0,
      comm,
    })
  }
  return rows
}

function readProcessMeta(pid, sample) {
  let uid = null
  try {
    uid = fs.statSync(`/proc/${pid}`).uid
  } catch {
    // The process may exit while sampling.
  }
  const cmdline = readText(`/proc/${pid}/cmdline`)
  const command = cmdline?.trim()
    ? cmdline.replace(/\0/g, " ").trim().slice(0, 240)
    : `[${sample.comm}]`
  return {
    starttime: sample.starttime,
    user: uid === null ? "?" : userName(uid),
    command,
  }
}

function taskCounts(samples) {
  const counts = { total: samples.size, running: 0, sleeping: 0, stopped: 0, zombie: 0 }
  for (const sample of samples.values()) {
    switch (sample.state.charAt(0)) {
      case "R":
        counts.running += 1
        break
      case "T":
      case "t":
        counts.stopped += 1
        break
      case "Z":
        counts.zombie += 1
        break
      default:
        counts.sleeping += 1
    }
  }
  return counts
}

function buildProcesses(previous, current, metaCache, windowSec, memoryTotalKb, uptimeSec) {
  const processes = []
  for (const [pid, sample] of current) {
    let meta = metaCache.get(pid)
    if (!meta || meta.starttime !== sample.starttime) {
      meta = readProcessMeta(pid, sample)
      metaCache.set(pid, meta)
    }
    const before = previous.get(pid)
    const ticks =
      before && before.starttime === sample.starttime
        ? Math.max(
            0,
            sample.utime + sample.stime - (before.utime + before.stime),
          )
        : 0
    const rssKb = Math.round(sample.rssPages * PAGE_SIZE_KB)
    processes.push({
      pid,
      ppid: sample.ppid,
      user: meta.user,
      state: (sample.state.charAt(0) || "?").toUpperCase(),
      cpuPct:
        windowSec > 0
          ? Math.round((ticks / CLOCK_TICKS / windowSec) * 1000) / 10
          : 0,
      memPct:
        memoryTotalKb > 0
          ? Math.round((rssKb / memoryTotalKb) * 1000) / 10
          : 0,
      rssKb,
      cpuTimeSec: Math.round((sample.utime + sample.stime) / CLOCK_TICKS),
      elapsedSec: Math.max(0, Math.round(uptimeSec - sample.starttime / CLOCK_TICKS)),
      command: meta.command,
    })
  }
  for (const pid of metaCache.keys()) {
    if (!current.has(pid)) metaCache.delete(pid)
  }
  return processes.sort(
    (left, right) => right.cpuPct - left.cpuPct || right.memPct - left.memPct,
  )
}

function containerList(processes) {
  if (processes.length === 0) return []
  let cpuPct = 0
  let memPct = 0
  let rssKb = 0
  for (const process of processes) {
    cpuPct += process.cpuPct
    memPct += process.memPct
    rssKb += process.rssKb
  }
  return [
    {
      id: "workspace",
      name: "Workspace",
      processCount: processes.length,
      cpuPct: Math.round(cpuPct * 10) / 10,
      memPct: Math.round(memPct * 10) / 10,
      rssKb,
    },
  ]
}

/**
 * Continuous /proc sampler shared by every subscriber of one workspace. Only
 * runs while at least one SSE client is connected; no subprocesses are spawned
 * and process metadata is cached per PID/starttime so unchanged processes only
 * read one `stat` file per sample.
 */
function createWorkspaceMetricsSampler(options) {
  const hostname = os.hostname()
  const kernel = os.release()
  const cpuModel = readCpuModel()
  const metaCache = new Map()
  let running = false
  let timer = null
  let previousCpu = null
  let previousProcs = new Map()
  let previousAt = 0
  let sampleCount = 0
  let cachedDisk

  const clearTimer = () => {
    if (timer) clearTimeout(timer)
    timer = null
  }

  const schedule = (delay) => {
    if (!running) return
    clearTimer()
    timer = setTimeout(() => {
      timer = null
      if (!running) return
      try {
        sample()
      } catch (error) {
        logError(error)
      }
      schedule(METRICS_INTERVAL_MS)
    }, delay)
    timer.unref?.()
  }

  const sample = () => {
    const now = Date.now()
    const cpuNow = readCpuStats()
    const procsNow = readProcessSnapshot()
    // Hide the broker process itself from the process table (the old API
    // sampler excluded its own shell for the same reason).
    procsNow.delete(process.pid)
    const elapsedMs = Math.max(1, now - previousAt)
    const windowSec = elapsedMs / 1000
    const memory = {
      ...memoryMetrics(readMeminfo()),
      ...readCgroupMemory(),
    }
    const uptimeSec = os.uptime()
    if (sampleCount % DISK_EVERY_SAMPLES === 0) cachedDisk = readDiskMetrics()
    sampleCount += 1
    const processes = buildProcesses(
      previousProcs,
      procsNow,
      metaCache,
      windowSec,
      memory.totalKb,
      uptimeSec,
    )
    const metrics = {
      // Stamped by the API relay / Electron main, which know the workspace id.
      workspaceId: "",
      sampledAt: new Date(now).toISOString(),
      sampleMs: elapsedMs,
      hostname,
      kernel,
      uptimeSec: Math.round(uptimeSec),
      loadAvg: os.loadavg().slice(0, 3),
      cpu: cpuMetrics(previousCpu ?? cpuNow, cpuNow, cpuModel),
      memory,
      tasks: taskCounts(procsNow),
      ...(cachedDisk ? { disk: cachedDisk } : {}),
      processes: processes.slice(0, PROCESS_LIMIT),
      containers: containerList(processes),
    }
    previousCpu = cpuNow
    previousProcs = procsNow
    previousAt = now
    options.onSample(metrics)
  }

  return {
    start() {
      if (running) return
      running = true
      sampleCount = 0
      cachedDisk = undefined
      metaCache.clear()
      previousCpu = readCpuStats()
      previousProcs = readProcessSnapshot()
      previousProcs.delete(process.pid)
      previousAt = Date.now()
      schedule(FIRST_METRICS_DELAY_MS)
    },
    stop() {
      running = false
      clearTimer()
      previousCpu = null
      previousProcs = new Map()
      metaCache.clear()
    },
  }
}
/* ------------------------------------------------------------------ */
/* Loopback HTTP + SSE server                                          */
/* ------------------------------------------------------------------ */

function startEventServer() {
  const epoch = crypto.randomBytes(6).toString("hex")
  const startedAt = Date.now()
  let seq = 0
  let emptySince = Date.now()
  let shuttingDown = false
  const clients = new Set()

  const releaseClient = (response) => {
    if (!clients.delete(response)) return
    if (clients.size === 0) {
      metricsSampler.stop()
      emptySince = Date.now()
    }
  }

  const broadcastEvent = (eventName, payload) => {
    const frame = `id: ${payload.seq}\nevent: ${eventName}\ndata: ${JSON.stringify(payload)}\n\n`
    for (const response of clients) {
      try {
        response.write(frame)
      } catch {
        releaseClient(response)
      }
    }
  }

  const watcher = createWorkspaceWatcher({
    onChange: ({ changes, truncated }) => {
      seq += 1
      broadcastEvent("change", { type: "change", seq, epoch, changes, truncated })
    },
  })

  const metricsSampler = createWorkspaceMetricsSampler({
    onSample(metrics) {
      if (clients.size === 0) return
      seq += 1
      broadcastEvent("metrics", { type: "metrics", seq, epoch, metrics })
    },
  })

  let keepalive = null

  const shutdown = () => {
    if (shuttingDown) return
    shuttingDown = true
    if (keepalive) clearInterval(keepalive)
    keepalive = null
    metricsSampler.stop()
    watcher.close()
    for (const response of clients) {
      try {
        response.end()
      } catch {
        // The client may already be gone.
      }
    }
    clients.clear()
    server.close(() => process.exit(0))
    const force = setTimeout(() => process.exit(0), 500)
    force.unref?.()
  }

  const server = http.createServer((request, response) => {
    const pathname = (request.url || "/").split("?")[0]
    if (request.method === "GET" && pathname === "/health") {
      const body = JSON.stringify({
        ok: true,
        version: VERSION,
        pid: process.pid,
        port: PORT,
        epoch,
        seq,
        degraded: watcher.state.degraded,
        mode: watcher.state.mode,
        clients: clients.size,
        startedAt,
      })
      response.writeHead(200, {
        "content-type": "application/json",
        "content-length": Buffer.byteLength(body),
        "cache-control": "no-store",
      })
      response.end(body)
      return
    }
    if (request.method === "GET" && pathname === "/events") {
      response.writeHead(200, {
        "content-type": "text/event-stream; charset=utf-8",
        "cache-control": "no-cache, no-transform",
        connection: "keep-alive",
        "x-accel-buffering": "no",
      })
      response.write("retry: 1000\n\n")
      response.write(
        `id: ${seq}\nevent: ready\ndata: ${JSON.stringify({
          type: "ready",
          seq,
          epoch,
          degraded: watcher.state.degraded,
        })}\n\n`,
      )
      clients.add(response)
      emptySince = null
      metricsSampler.start()
      const release = () => releaseClient(response)
      request.on("close", release)
      response.on("error", release)
      return
    }
    response.writeHead(404, { "content-type": "application/json" })
    response.end(JSON.stringify({ error: "not_found" }))
  })

  server.on("error", (error) => {
    if (error && error.code === "EADDRINUSE") {
      log("event broker already listening")
      process.exit(0)
      return
    }
    logError(error)
    process.exit(1)
  })

  keepalive = setInterval(() => {
    for (const response of clients) {
      try {
        response.write(": ping\n\n")
      } catch {
        releaseClient(response)
      }
    }
    if (
      clients.size === 0 &&
      emptySince !== null &&
      Date.now() - emptySince >= IDLE_SHUTDOWN_MS
    ) {
      log("no subscribers; shutting down")
      shutdown()
    }
  }, KEEPALIVE_MS)
  keepalive.unref?.()

  server.listen(PORT, HOST, () => {
    log(`listening on ${HOST}:${PORT} (pid ${process.pid})`)
    watcher.start()
  })

  return shutdown
}
/* ------------------------------------------------------------------ */
/* Commands                                                            */
/* ------------------------------------------------------------------ */

function commandServe() {
  const shutdown = startEventServer()
  const stop = () => {
    try {
      shutdown()
    } catch {
      process.exit(0)
    }
  }
  process.on("SIGTERM", stop)
  process.on("SIGINT", stop)
  // The HTTP server and timers own the process lifetime.
  return new Promise(() => {})
}

async function commandEnsure() {
  const existing = await fetchHealth(500)
  if (existing) return { ...existing, ensured: false }
  try {
    fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 })
  } catch {
    // An unwritable state dir only disables the log file; the broker can still
    // run in memory and serve the workbench.
  }
  let stdio = "ignore"
  try {
    try {
      const stat = fs.statSync(LOG_FILE)
      if (stat.size > 512 * 1024) fs.truncateSync(LOG_FILE, 0)
    } catch {
      // No log file yet.
    }
    const fd = fs.openSync(LOG_FILE, "a", 0o600)
    stdio = ["ignore", fd, fd]
  } catch {
    stdio = "ignore"
  }
  const script = process.argv[1]
  const child = spawn(process.execPath, [script, "serve"], {
    detached: true,
    stdio,
    env: process.env,
  })
  child.unref()
  if (Array.isArray(stdio) && typeof stdio[1] === "number") {
    try {
      fs.closeSync(stdio[1])
    } catch {
      // The child owns its copy of the descriptor.
    }
  }
  const deadline = Date.now() + 5_000
  while (Date.now() < deadline) {
    await sleep(80)
    const health = await fetchHealth(500)
    if (health) return { ...health, ensured: true }
  }
  throw new Error("The workspace event broker did not start")
}

function commandStream() {
  return new Promise((resolve, reject) => {
    const request = http.request(
      {
        host: HOST,
        port: PORT,
        path: "/events",
        method: "GET",
        headers: { Accept: "text/event-stream" },
      },
      (response) => {
        if (response.statusCode !== 200) {
          reject(new Error(`Event stream failed with status ${response.statusCode}`))
          return
        }
        response.on("data", (chunk) => process.stdout.write(chunk))
        response.on("end", () => resolve(undefined))
        response.on("error", reject)
      },
    )
    const stop = () => {
      try {
        request.destroy()
      } catch {
        // Already closed.
      }
      resolve(undefined)
    }
    process.on("SIGTERM", stop)
    process.on("SIGINT", stop)
    request.on("error", reject)
    request.end()
  })
}

async function main() {
  const args = parseArgs(process.argv.slice(2))
  const command = args._[0] || "help"
  switch (command) {
    case "version":
    case "probe":
      return { ok: true, version: VERSION, port: PORT }
    case "health": {
      const health = await fetchHealth(1_000)
      if (!health) throw new Error("The workspace event broker is not running")
      return health
    }
    case "ensure":
      return await commandEnsure()
    case "stream": {
      const health = (await fetchHealth(500)) || (await commandEnsure())
      if (!health) throw new Error("The workspace event broker is not running")
      return await commandStream()
    }
    case "serve":
    case "daemon":
    case "watch":
      return await commandServe()
    default:
      return {
        ok: true,
        version: VERSION,
        usage: ["serve", "ensure", "health", "stream", "version"],
      }
  }
}

main()
  .then((result) => {
    if (result !== undefined) {
      process.stdout.write(`${JSON.stringify(result)}\n`)
    }
    process.exitCode = 0
  })
  .catch((error) => {
    process.stderr.write(
      `${JSON.stringify({
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      })}\n`,
    )
    process.exitCode = 1
  })
