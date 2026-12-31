#!/usr/bin/env node
/**
 * N8code workspace terminal history.
 *
 * Runs inside the workspace as the session's Linux user. Plain append-only
 * segment files under `~/.n8code/terminal-history/<session>/` keep raw
 * terminal output for every workbench tmux session (not agent sessions), so
 * every client connected to the same workspace sees the same history.
 *
 * No SQLite and no host service: tmux `pipe-pane` pipes pane output into
 * `append`, and readers (control plane or Electron main over SSH) invoke the
 * small command surface below. Commands print one JSON object on stdout.
 *
 *   append --session <name>
 *   tail   --session <name> [--lines n]
 *   page   --session <name> [--before n] [--start n] [--limit n]
 *   search --session <name> --query <text> [--limit n]
 *   clear  --session <name>
 *   seed   --session <name>            (plain text stdin, only when empty)
 *   info   --session <name>
 */
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { spawnSync } from "node:child_process"

const VERSION = "1.0.0"
const ROOT = path.resolve(
  process.env.N8CODE_TERMINAL_HISTORY_ROOT ||
    path.join(os.homedir(), ".n8code", "terminal-history"),
)
const MAX_RETENTION_LINES = 2_000_000
const MAX_RETENTION_BYTES = 256 * 1024 * 1024
const SEGMENT_MAX_LINES = 2_000
const SEGMENT_MAX_BYTES = 1024 * 1024
const SEGMENT_HARD_MAX_BYTES = 16 * 1024 * 1024
const MAX_TAIL_LINES = 50_000
const MAX_TAIL_BYTES = 12 * 1024 * 1024
const MAX_PAGE_LIMIT = 500
const MAX_SEARCH_LIMIT = 200
const MAX_SEARCH_QUERY = 200
const MAX_SEARCH_TEXT = 4_000
const META_FLUSH_BYTES = 64 * 1024
const META_FLUSH_MS = 500
const SEGMENT_RE = /^seg-(\d+)\.log$/

function parseArgs(argv) {
  const result = { _: [] }
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]
    if (!arg) continue
    if (arg.startsWith("--")) {
      const equals = arg.indexOf("=")
      if (equals !== -1) {
        result[arg.slice(2, equals)] = arg.slice(equals + 1)
        continue
      }
      const key = arg.slice(2)
      const next = argv[index + 1]
      if (next === undefined || next.startsWith("--")) {
        result[key] = true
      } else {
        result[key] = next
        index += 1
      }
      continue
    }
    result._.push(arg)
  }
  return result
}

function clampInt(value, min, max, fallback) {
  const parsed = Number(value)
  if (!Number.isFinite(parsed)) return fallback
  return Math.min(max, Math.max(min, Math.round(parsed)))
}

function pathExists(target) {
  try {
    fs.accessSync(target)
    return true
  } catch {
    return false
  }
}

function ensureDir(directory, mode = 0o700) {
  const existed = pathExists(directory)
  fs.mkdirSync(directory, { recursive: true, mode })
  if (!existed) {
    try {
      fs.chmodSync(directory, mode)
    } catch {
      // Best effort on filesystems without POSIX modes.
    }
  }
}

function writeJsonAtomic(file, value) {
  ensureDir(path.dirname(file), 0o700)
  const tmp = `${file}.tmp-${process.pid}`
  try {
    fs.writeFileSync(tmp, `${JSON.stringify(value)}\n`, { mode: 0o600 })
    try {
      fs.chmodSync(tmp, 0o600)
    } catch {
      // Best effort.
    }
    fs.renameSync(tmp, file)
  } finally {
    try {
      fs.unlinkSync(tmp)
    } catch {
      // The rename consumed it.
    }
  }
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, "utf8"))
  } catch {
    return null
  }
}

function sessionName(args) {
  const value = typeof args.session === "string" ? args.session.trim() : ""
  if (!/^[A-Za-z0-9._-]{1,120}$/.test(value)) {
    throw new Error("A valid terminal session is required")
  }
  const directory = path.resolve(ROOT, value)
  if (directory !== ROOT && !directory.startsWith(`${ROOT}${path.sep}`)) {
    throw new Error("Invalid terminal session path")
  }
  return { name: value, directory }
}

function segmentFileName(id) {
  return `seg-${String(id).padStart(8, "0")}`
}

function segmentPaths(directory, id) {
  const base = path.join(directory, segmentFileName(id))
  return { log: `${base}.log`, meta: `${base}.json` }
}

function countNewlines(buffer) {
  let count = 0
  for (let index = 0; index < buffer.length; index += 1) {
    if (buffer[index] === 0x0a) count += 1
  }
  return count
}

function listSegmentIds(directory) {
  let names = []
  try {
    names = fs.readdirSync(directory)
  } catch {
    return []
  }
  const ids = []
  for (const name of names) {
    const match = SEGMENT_RE.exec(name)
    if (!match) continue
    const id = Number(match[1])
    if (Number.isSafeInteger(id) && id >= 0) ids.push(id)
  }
  return ids.sort((left, right) => left - right)
}

function readSegmentInfo(directory, id) {
  const paths = segmentPaths(directory, id)
  let stat
  try {
    stat = fs.statSync(paths.log)
  } catch {
    return null
  }
  if (!stat.isFile()) return null
  const meta = readJson(paths.meta)
  let lines = null
  let createdAt = Date.now()
  if (
    meta &&
    typeof meta === "object" &&
    meta.bytes === stat.size &&
    Number.isInteger(meta.lines) &&
    meta.lines >= 0
  ) {
    lines = meta.lines
    if (Number.isFinite(meta.createdAt)) createdAt = meta.createdAt
  } else {
    try {
      lines = countNewlines(fs.readFileSync(paths.log))
    } catch {
      return null
    }
    if (meta && Number.isFinite(meta.createdAt)) createdAt = meta.createdAt
  }
  return {
    id,
    log: paths.log,
    meta: paths.meta,
    bytes: stat.size,
    lines,
    createdAt,
  }
}

function sessionSegments(directory) {
  let offset = 0
  const segments = []
  for (const id of listSegmentIds(directory)) {
    const info = readSegmentInfo(directory, id)
    if (!info) continue
    segments.push({ ...info, firstLine: offset })
    offset += info.lines
  }
  return { segments, totalLines: offset }
}

function segmentRawLines(content) {
  // Splitting on newline yields newlineCount completed lines after dropping
  // the final element (the empty string after a trailing newline, or the
  // current unterminated line).
  const lines = content.split("\n")
  lines.pop()
  return lines
}

function stripAnsi(value) {
  return (
    value
      // biome-ignore lint/suspicious/noControlCharactersInRegex: strip CSI terminal escapes
      .replace(/\u001b\[[0-?]*[ -/]*[@-~]/g, "")
      // biome-ignore lint/suspicious/noControlCharactersInRegex: strip OSC terminal escapes
      .replace(/\u001b\][^\u0007]*(?:\u0007|\u001b\\)/g, "")
      // biome-ignore lint/suspicious/noControlCharactersInRegex: strip other Fe escapes
      .replace(/\u001b[@-_]/g, "")
      .replace(/\r/g, "")
      // biome-ignore lint/suspicious/noControlCharactersInRegex: strip non-printable C0 controls except tab
      .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, "")
  )
}

function readPlainLines(segments, from, to) {
  const result = []
  if (to <= from) return result
  for (const segment of segments) {
    const start = segment.firstLine
    const end = start + segment.lines
    if (end <= from || start >= to) continue
    let content
    try {
      content = fs.readFileSync(segment.log, "utf8")
    } catch {
      continue
    }
    const raw = segmentRawLines(content)
    const takeFrom = Math.max(from, start) - start
    const takeTo = Math.min(to, end) - start
    for (let index = takeFrom; index < takeTo; index += 1) {
      const rawLine = raw[index] ?? ""
      result.push({
        line: start + index,
        text: stripAnsi(rawLine),
      })
    }
  }
  return result
}

function pruneSegments(directory, activeId) {
  const stats = sessionSegments(directory)
  let totalLines = stats.totalLines
  let totalBytes = stats.segments.reduce((sum, segment) => sum + segment.bytes, 0)
  const removals = []
  for (const segment of stats.segments) {
    if (totalLines <= MAX_RETENTION_LINES && totalBytes <= MAX_RETENTION_BYTES) {
      break
    }
    if (activeId !== undefined && segment.id === activeId) continue
    removals.push(segment)
    totalLines -= segment.lines
    totalBytes -= segment.bytes
  }
  for (const segment of removals) {
    for (const file of [segment.log, segment.meta]) {
      try {
        fs.unlinkSync(file)
      } catch {
        // Already gone.
      }
    }
  }
}

/* ------------------------------------------------------------------ */
/* Writer                                                              */
/* ------------------------------------------------------------------ */

function commandAppend(args) {
  const { directory } = sessionName(args)
  ensureDir(ROOT, 0o700)
  ensureDir(directory, 0o700)
  pruneSegments(directory)

  const existingIds = listSegmentIds(directory)
  let nextId = existingIds.length > 0 ? existingIds[existingIds.length - 1] + 1 : 1
  let fd = null
  let lines = 0
  let bytes = 0
  let createdAt = Date.now()
  let lastMetaBytes = 0
  let lastMetaAt = Date.now()
  let lastMetaLines = 0

  const openSegment = () => {
    const paths = segmentPaths(directory, nextId)
    fd = fs.openSync(paths.log, "a", 0o600)
    try {
      fs.chmodSync(paths.log, 0o600)
    } catch {
      // Best effort.
    }
    lines = 0
    bytes = 0
    createdAt = Date.now()
    lastMetaBytes = 0
    lastMetaAt = Date.now()
    lastMetaLines = 0
    writeMeta()
  }

  const writeMeta = () => {
    if (fd === null) return
    const paths = segmentPaths(directory, nextId)
    try {
      writeJsonAtomic(paths.meta, {
        version: 1,
        id: nextId,
        lines,
        bytes,
        createdAt,
        updatedAt: Date.now(),
      })
      lastMetaBytes = bytes
      lastMetaLines = lines
      lastMetaAt = Date.now()
    } catch {
      // The live terminal must keep working if metadata cannot be written.
    }
  }

  const maybeWriteMeta = () => {
    if (
      bytes - lastMetaBytes >= META_FLUSH_BYTES ||
      lines - lastMetaLines >= 50 ||
      Date.now() - lastMetaAt >= META_FLUSH_MS
    ) {
      writeMeta()
    }
  }

  const rotate = () => {
    if (fd !== null) {
      writeMeta()
      try {
        fs.closeSync(fd)
      } catch {
        // Already closed.
      }
      fd = null
    }
    const endedId = nextId
    nextId += 1
    pruneSegments(directory, endedId)
    try {
      openSegment()
    } catch {
      fd = null
    }
  }

  let closing = false
  const shutdown = () => {
    if (closing) return
    closing = true
    if (fd !== null) {
      writeMeta()
      try {
        fs.closeSync(fd)
      } catch {
        // Already closed.
      }
      fd = null
      if (lines === 0 && bytes === 0) {
        const paths = segmentPaths(directory, nextId)
        for (const file of [paths.log, paths.meta]) {
          try {
            fs.unlinkSync(file)
          } catch {
            // Already gone.
          }
        }
      } else {
        pruneSegments(directory)
      }
    }
  }

  try {
    openSegment()
  } catch {
    fd = null
  }

  process.stdin.on("data", (chunk) => {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
    if (buffer.length === 0) return
    let offset = 0
    while (offset < buffer.length) {
      if (fd === null) {
        try {
          ensureDir(ROOT, 0o700)
          ensureDir(directory, 0o700)
          openSegment()
        } catch {
          return
        }
      }
      // Write up to a line boundary where this segment reaches its line/byte
      // target, so one large chunk still rotates cleanly and segments stay
      // page-friendly. A partial line at the end of the chunk is kept whole
      // and rotates only after its newline arrives.
      let end = offset
      let foundCut = false
      let lineCount = lines
      let byteCount = bytes
      while (end < buffer.length) {
        const newline = buffer.indexOf(0x0a, end)
        if (newline === -1) {
          end = buffer.length
          break
        }
        lineCount += 1
        byteCount += newline - end + 1
        end = newline + 1
        if (
          lineCount >= SEGMENT_MAX_LINES ||
          byteCount >= SEGMENT_MAX_BYTES
        ) {
          foundCut = true
          break
        }
      }
      if (end === offset) {
        end = buffer.length
      } else if (!foundCut) {
        // Include the trailing partial line; it stays in this segment and
        // rotates when its newline arrives in a later chunk.
        const tail = buffer.length
        if (tail > end) {
          end = tail
        }
      }
      try {
        fs.writeSync(fd, buffer.subarray(offset, end))
      } catch {
        try {
          rotate()
        } catch {
          // Drop this chunk rather than disturbing the pane.
        }
        return
      }
      const written = end - offset
      bytes += written
      lines += countNewlines(buffer.subarray(offset, end))
      offset = end
      if (foundCut || bytes >= SEGMENT_HARD_MAX_BYTES) {
        rotate()
      }
    }
    maybeWriteMeta()
  })
  process.stdin.on("end", () => {
    shutdown()
    process.exit(0)
  })
  process.stdin.on("error", () => {
    shutdown()
    process.exit(0)
  })
  process.on("SIGTERM", () => {
    shutdown()
    process.exit(0)
  })
  process.on("SIGINT", () => {
    shutdown()
    process.exit(0)
  })
  // Keep the process alive until tmux closes the pipe.
  return new Promise(() => {})
}

/* ------------------------------------------------------------------ */
/* Readers                                                             */
/* ------------------------------------------------------------------ */

function commandInfo(args) {
  const { directory } = sessionName(args)
  const { segments, totalLines } = sessionSegments(directory)
  return {
    ok: true,
    version: VERSION,
    totalLines,
    totalBytes: segments.reduce((sum, segment) => sum + segment.bytes, 0),
    segments: segments.length,
  }
}

function seedFromTmux(session, directory) {
  if (listSegmentIds(directory).length > 0) return false
  try {
    const captured = spawnSync(
      "tmux",
      ["capture-pane", "-p", "-J", "-t", session, "-S", "-"],
      {
        encoding: "utf8",
        maxBuffer: 64 * 1024 * 1024,
        timeout: 5_000,
      },
    )
    if (captured.status !== 0 || typeof captured.stdout !== "string") return false
    if (captured.stdout.length === 0) return false
    return writeSeed(directory, Buffer.from(captured.stdout))
  } catch {
    return false
  }
}

function commandTail(args) {
  const { name, directory } = sessionName(args)
  if (args["seed-tmux"] === true) {
    seedFromTmux(name, directory)
  }
  const requested = clampInt(args.lines, 1, MAX_TAIL_LINES, 5_000)
  const { segments, totalLines } = sessionSegments(directory)
  if (segments.length === 0) {
    return { ok: true, data: "", totalLines: 0, truncated: false }
  }
  const pieces = []
  let collectedLines = 0
  let collectedBytes = 0
  let olderRemain = false
  for (let index = segments.length - 1; index >= 0; index -= 1) {
    const segment = segments[index]
    let content
    try {
      content = fs.readFileSync(segment.log, "utf8")
    } catch {
      continue
    }
    pieces.push(content)
    collectedLines += countNewlines(Buffer.from(content))
    collectedBytes += Buffer.byteLength(content)
    if (collectedLines > requested || collectedBytes >= MAX_TAIL_BYTES) {
      olderRemain = index > 0 || collectedLines > requested
      break
    }
  }
  pieces.reverse()
  const combined = pieces.join("")
  const endedWithNewline = combined.endsWith("\n")
  const parts = combined.split("\n")
  if (endedWithNewline) parts.pop()
  const start = Math.max(0, parts.length - requested)
  const selected = parts.slice(start)
  let truncated = olderRemain || totalLines > selected.length
  while (
    selected.length > 1 &&
    Buffer.byteLength(selected.join("\n")) > MAX_TAIL_BYTES
  ) {
    selected.shift()
    truncated = true
  }
  const data =
    selected.length > 0
      ? `${selected.join("\n")}${endedWithNewline ? "\n" : ""}`
      : ""
  return { ok: true, data, totalLines, truncated }
}

function commandPage(args) {
  const { directory } = sessionName(args)
  const limit = clampInt(args.limit, 1, MAX_PAGE_LIMIT, 200)
  const { segments, totalLines } = sessionSegments(directory)
  let from
  let to
  if (args.start !== undefined && args.start !== true) {
    const start = clampInt(args.start, 0, totalLines, totalLines)
    from = start
    to = Math.min(totalLines, start + limit)
  } else {
    const before =
      args.before !== undefined && args.before !== true
        ? clampInt(args.before, 0, totalLines, totalLines)
        : totalLines
    to = before
    from = Math.max(0, to - limit)
  }
  const lines = readPlainLines(segments, from, to)
  return {
    ok: true,
    lines,
    firstLine: from,
    lastLine: to,
    totalLines,
    hasMore: from > 0,
    hasNewer: to < totalLines,
  }
}

function commandSearch(args) {
  const { directory } = sessionName(args)
  const query = typeof args.query === "string" ? args.query : ""
  if (!query || query.length > MAX_SEARCH_QUERY) {
    throw new Error("A search query of 1-200 characters is required")
  }
  const limit = clampInt(args.limit, 1, MAX_SEARCH_LIMIT, 100)
  const needle = query.toLowerCase()
  const { segments, totalLines } = sessionSegments(directory)
  const matches = []
  let truncated = false
  outer: for (let index = segments.length - 1; index >= 0; index -= 1) {
    const segment = segments[index]
    let content
    try {
      content = fs.readFileSync(segment.log, "utf8")
    } catch {
      continue
    }
    const raw = segmentRawLines(content)
    for (let lineIndex = raw.length - 1; lineIndex >= 0; lineIndex -= 1) {
      const plain = stripAnsi(raw[lineIndex] ?? "")
      if (!plain.toLowerCase().includes(needle)) continue
      matches.push({
        line: segment.firstLine + lineIndex,
        text: plain.length > MAX_SEARCH_TEXT ? plain.slice(0, MAX_SEARCH_TEXT) : plain,
      })
      if (matches.length >= limit) {
        truncated = true
        break outer
      }
    }
  }
  matches.sort((left, right) => left.line - right.line)
  return { ok: true, matches, totalLines, truncated }
}

function commandClear(args) {
  const { directory } = sessionName(args)
  try {
    fs.rmSync(directory, { recursive: true, force: true })
  } catch {
    // Already gone.
  }
  return { ok: true }
}

async function readStdin(limit = 64 * 1024 * 1024) {
  const chunks = []
  let total = 0
  for await (const chunk of process.stdin) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
    total += buffer.length
    if (total > limit) throw new Error("Seed input is too large")
    chunks.push(buffer)
  }
  return Buffer.concat(chunks)
}

function writeSeed(directory, input) {
  if (input.length === 0) return false
  ensureDir(ROOT, 0o700)
  ensureDir(directory, 0o700)
  if (listSegmentIds(directory).length > 0) return false
  let content = input
  if (content[content.length - 1] !== 0x0a) {
    content = Buffer.concat([content, Buffer.from("\n")])
  }
  const id = 1
  const paths = segmentPaths(directory, id)
  fs.writeFileSync(paths.log, content, { mode: 0o600 })
  try {
    fs.chmodSync(paths.log, 0o600)
  } catch {
    // Best effort.
  }
  const lines = countNewlines(content)
  writeJsonAtomic(paths.meta, {
    version: 1,
    id,
    lines,
    bytes: content.length,
    createdAt: Date.now(),
    updatedAt: Date.now(),
  })
  pruneSegments(directory)
  return true
}

/**
 * Seed plain text captured from an existing tmux pane only when the session
 * has no history yet. This gives sessions created before history capture was
 * enabled a one-time tail (up to tmux's 50k history limit).
 */
async function commandSeed(args) {
  const { directory } = sessionName(args)
  const existing = listSegmentIds(directory)
  if (existing.length > 0) {
    // Drain stdin so the capture-pane writer does not see EPIPE.
    await readStdin().catch(() => undefined)
    return { ok: true, skipped: true }
  }
  const input = await readStdin()
  if (input.length === 0) return { ok: true, skipped: true }
  const seeded = writeSeed(directory, input)
  if (!seeded) return { ok: true, skipped: true }
  return { ok: true, seeded: true, lines: countNewlines(input) }
}

async function main() {
  const args = parseArgs(process.argv.slice(2))
  const command = args._[0] || "help"
  switch (command) {
    case "append":
      return await commandAppend(args)
    case "tail":
      return commandTail(args)
    case "page":
      return commandPage(args)
    case "search":
      return commandSearch(args)
    case "clear":
      return commandClear(args)
    case "seed":
      return await commandSeed(args)
    case "info":
      return commandInfo(args)
    case "version":
    case "probe":
      return { ok: true, version: VERSION, supported: true }
    default:
      return {
        ok: true,
        version: VERSION,
        usage: [
          "append --session <name>",
          "tail --session <name> [--lines n]",
          "page --session <name> [--before n] [--start n] [--limit n]",
          "search --session <name> --query <text> [--limit n]",
          "clear --session <name>",
          "seed --session <name>  (plain text on stdin, only when empty)",
          "info --session <name>",
        ],
      }
  }
}

main()
  .then((result) => {
    if (result !== undefined) process.stdout.write(`${JSON.stringify(result)}\n`)
    process.exitCode = 0
  })
  .catch((error) => {
    process.stdout.write(
      `${JSON.stringify({
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      })}\n`,
    )
    process.exitCode = 1
  })
