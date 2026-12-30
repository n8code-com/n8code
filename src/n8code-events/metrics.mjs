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

function cpuMetrics(previous, current) {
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
      cpu: cpuMetrics(previousCpu ?? cpuNow, cpuNow),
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
