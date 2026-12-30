#!/usr/bin/env node
/**
 * N8code local file history.
 *
 * Runs inside the workspace. Both the Electron main process and the browser
 * API call this helper over SSH, so every client sees the same versions.
 * Snapshots live under `~/.n8code/history`, outside the project folders, and
 * never touch Git.
 *
 * Commands are line-oriented and return one JSON object on stdout:
 *   version, save, delete, rename, list, recent, diff, restore, forget, clear,
 *   config, config-set, record, watch
 */
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import crypto from "node:crypto"

const VERSION = "1.0.0"
const WORKSPACE_ROOT = path.resolve(
  process.env.N8CODE_WORKSPACE_ROOT || path.join(os.homedir(), "workspace"),
)
const HISTORY_ROOT = path.resolve(
  process.env.N8CODE_HISTORY_ROOT || path.join(os.homedir(), ".n8code", "history"),
)
const FILES_DIR = path.join(HISTORY_ROOT, "files")
const CONFIG_FILE = path.join(HISTORY_ROOT, "config.json")
const PRUNE_MARKER = path.join(HISTORY_ROOT, ".prune")
const SAVE_LOCK = path.join(HISTORY_ROOT, ".save-lock")
const MAX_WALK_FILES = 20_000
const MAX_DELETE_TREE_FILES = 2_000
const MAX_DIFF_BYTES = 1_500_000

const DEFAULT_CONFIG = {
  enabled: true,
  watch: true,
  maxEntries: 50,
  retentionDays: 30,
  maxWorkspaceMb: 512,
  maxFileKb: 2048,
  mergeWindowSeconds: 5,
  watchExclude: [
    ".git",
    ".n8code",
    "node_modules",
    "dist",
    "build",
    ".next",
    "target",
    "vendor",
    ".venv",
    "venv",
    "__pycache__",
    "coverage",
    ".cache",
    ".turbo",
    ".parcel-cache",
  ],
}

const SOURCES = new Set(["editor", "explorer", "replace", "watch", "restore", "system"])
const KINDS = new Set(["save", "before", "delete", "rename", "restore", "external"])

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

function log(message) {
  process.stdout.write(`[n8code-history] ${message}\n`)
}

function logError(error) {
  const message = error instanceof Error ? error.message : String(error)
  process.stderr.write(`[n8code-history] ${message}\n`)
}

function ensureDir(directory, mode = 0o700) {
  const existed = pathExists(directory)
  fs.mkdirSync(directory, { recursive: true, mode })
  if (!existed) {
    try {
      fs.chmodSync(directory, mode)
    } catch {
      // Best effort on filesystems that do not implement POSIX modes.
    }
  }
}

function writeFileAtomic(file, data, mode = 0o600) {
  ensureDir(path.dirname(file), 0o700)
  const tmp = path.join(
    path.dirname(file),
    `.n8code-tmp-${process.pid}-${crypto.randomBytes(6).toString("hex")}`,
  )
  try {
    fs.writeFileSync(tmp, data, { mode })
    try {
      fs.chmodSync(tmp, mode)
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

function writeJsonAtomic(file, value) {
  writeFileAtomic(file, `${JSON.stringify(value)}\n`, 0o600)
}

function sleepSync(ms) {
  try {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms)
  } catch {
    // Atomics.wait is unavailable in some exotic environments; proceed.
  }
}

function acquireSaveLock(rel) {
  try {
    ensureDir(HISTORY_ROOT, 0o700)
  } catch {
    // History storage is unavailable; save without a lock and let the
    // snapshot step report a warning.
    return null
  }
  const token = `${process.pid}-${crypto.randomBytes(6).toString("hex")}`
  const deadline = Date.now() + 5_000
  for (;;) {
    try {
      const fd = fs.openSync(SAVE_LOCK, "wx", 0o600)
      try {
        fs.writeFileSync(fd, JSON.stringify({ path: rel, at: Date.now(), token }))
      } finally {
        fs.closeSync(fd)
      }
      return token
    } catch (error) {
      if (error?.code !== "EEXIST") return null
      const existing = readJson(SAVE_LOCK)
      if (!existing || Date.now() - Number(existing.at || 0) > 30_000) {
        try {
          fs.unlinkSync(SAVE_LOCK)
        } catch {
          // Another process reclaimed it first.
        }
        continue
      }
      if (Date.now() > deadline) return null
      sleepSync(25)
    }
  }
}

function releaseSaveLock(token) {
  if (!token) return
  const existing = readJson(SAVE_LOCK)
  if (existing?.token && existing.token !== token) return
  try {
    fs.unlinkSync(SAVE_LOCK)
  } catch {
    // Already gone.
  }
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, "utf8"))
  } catch {
    return null
  }
}

function sha256(value) {
  return crypto.createHash("sha256").update(value).digest("hex")
}

function lstatOrNull(abs) {
  try {
    return fs.lstatSync(abs)
  } catch (error) {
    if (error && error.code === "ENOENT") return null
    throw error
  }
}

function clampInt(value, min, max, fallback) {
  const parsed = Number(value)
  if (!Number.isFinite(parsed)) return fallback
  return Math.min(max, Math.max(min, Math.round(parsed)))
}

function sanitizeConfig(raw, base = DEFAULT_CONFIG) {
  const value = raw && typeof raw === "object" ? raw : {}
  const excludes = Array.isArray(value.watchExclude)
    ? value.watchExclude
    : typeof value.watchExclude === "string"
      ? value.watchExclude.split(/[,\n]/)
      : base.watchExclude
  return {
    enabled: value.enabled === undefined ? base.enabled : value.enabled !== false,
    watch: value.watch === undefined ? base.watch : value.watch !== false,
    maxEntries: clampInt(value.maxEntries, 1, 500, base.maxEntries),
    retentionDays: clampInt(value.retentionDays, 0, 3650, base.retentionDays),
    maxWorkspaceMb: clampInt(value.maxWorkspaceMb, 16, 10_240, base.maxWorkspaceMb),
    maxFileKb: clampInt(value.maxFileKb, 16, 4096, base.maxFileKb),
    mergeWindowSeconds: clampInt(
      value.mergeWindowSeconds,
      0,
      120,
      base.mergeWindowSeconds,
    ),
    watchExclude: Array.from(
      new Set(
        excludes
          .map((entry) => String(entry).trim())
          .filter(Boolean)
          .slice(0, 200),
      ),
    ),
  }
}

function readConfig() {
  const raw = readJson(CONFIG_FILE)
  return sanitizeConfig(raw && typeof raw === "object" ? raw : {}, DEFAULT_CONFIG)
}

function writeConfig(config) {
  ensureDir(HISTORY_ROOT, 0o700)
  writeJsonAtomic(CONFIG_FILE, { version: 1, ...config })
}

function ensureRoot() {
  ensureDir(HISTORY_ROOT, 0o700)
  ensureDir(FILES_DIR, 0o700)
  try {
    fs.chmodSync(HISTORY_ROOT, 0o700)
  } catch {
    // Best effort.
  }
  try {
    fs.chmodSync(FILES_DIR, 0o700)
  } catch {
    // Best effort.
  }
}

function resolveRelative(input) {
  const raw = String(input ?? "").replace(/\\/g, "/")
  if (!raw || raw.includes("\0")) {
    throw new Error("A file path is required")
  }
  const abs = path.resolve(WORKSPACE_ROOT, raw)
  if (abs !== WORKSPACE_ROOT && !abs.startsWith(WORKSPACE_ROOT + path.sep)) {
    throw new Error("Path escapes the workspace")
  }
  const rel = path.relative(WORKSPACE_ROOT, abs).split(path.sep).join("/")
  if (!rel) throw new Error("A path inside the workspace is required")
  return { abs, rel }
}

function pathKey(rel) {
  return sha256(rel).slice(0, 24)
}

function pathDirectory(rel) {
  return path.join(FILES_DIR, pathKey(rel))
}

function entriesDirectory(directory) {
  return path.join(directory, "entries")
}

function metaFile(directory) {
  return path.join(directory, "meta.json")
}

function entryMetaFile(directory, id) {
  return path.join(entriesDirectory(directory), `${id}.json`)
}

function entryBlobFile(directory, id) {
  return path.join(entriesDirectory(directory), `${id}.blob`)
}

function entrySummary(entry) {
  return {
    id: entry.id,
    at: entry.at,
    kind: entry.kind,
    source: entry.source,
    size: entry.size,
    hash: entry.hash,
    binary: entry.binary,
    mode: entry.mode,
  }
}

function listEntryMeta(directory) {
  let names = []
  try {
    names = fs.readdirSync(entriesDirectory(directory))
  } catch {
    return []
  }
  const entries = []
  for (const name of names) {
    if (!name.endsWith(".json")) continue
    const entry = readJson(path.join(entriesDirectory(directory), name))
    if (
      entry &&
      typeof entry.id === "string" &&
      typeof entry.at === "number" &&
      typeof entry.path === "string"
    ) {
      entries.push(entry)
    }
  }
  return entries.sort((left, right) => right.at - left.at)
}

function updateMeta(directory, rel, last) {
  const previous = readJson(metaFile(directory)) || {}
  const next = {
    version: 1,
    ...previous,
    path: rel,
    updatedAt: Date.now(),
  }
  if (last) next.last = entrySummary(last)
  else delete next.last
  writeJsonAtomic(metaFile(directory), next)
}

function removeEntryFiles(directory, id) {
  for (const file of [entryMetaFile(directory, id), entryBlobFile(directory, id)]) {
    try {
      fs.unlinkSync(file)
    } catch {
      // Already gone.
    }
  }
}

function pathExists(file) {
  try {
    fs.accessSync(file)
    return true
  } catch {
    return false
  }
}

function ensurePathDirectory(rel) {
  const directory = pathDirectory(rel)
  ensureDir(entriesDirectory(directory), 0o700)
  const meta = readJson(metaFile(directory))
  if (!meta || meta.path !== rel) {
    writeJsonAtomic(metaFile(directory), {
      version: 1,
      ...(meta && typeof meta === "object" ? meta : {}),
      path: rel,
      updatedAt: Date.now(),
    })
  }
  return directory
}

function looksBinary(buffer) {
  const sample = buffer.subarray(0, 8000)
  for (let index = 0; index < sample.length; index += 1) {
    if (sample[index] === 0) return true
  }
  return false
}

function prunePath(directory, rel, config) {
  const entries = listEntryMeta(directory)
  const cutoff =
    config.retentionDays > 0
      ? Date.now() - config.retentionDays * 24 * 60 * 60 * 1000
      : 0
  let kept = 0
  for (let index = 0; index < entries.length; index += 1) {
    const entry = entries[index]
    const overCount = index >= config.maxEntries
    const overAge = index > 0 && cutoff > 0 && entry.at < cutoff
    if (overCount || overAge) {
      removeEntryFiles(directory, entry.id)
    } else {
      kept += 1
    }
  }
  const remaining = listEntryMeta(directory)
  if (remaining.length === 0) {
    try {
      fs.rmSync(directory, { recursive: true, force: true })
    } catch {
      // Concurrent writer or already removed.
    }
    return
  }
  updateMeta(directory, rel, remaining[0])
  return kept
}

function pruneWorkspace(config) {
  try {
    const marker = fs.statSync(PRUNE_MARKER)
    if (Date.now() - marker.mtimeMs < 10 * 60 * 1000) return
  } catch {
    // No marker yet.
  }
  const files = []
  let directories = []
  try {
    directories = fs.readdirSync(FILES_DIR)
  } catch {
    return
  }
  for (const name of directories) {
    const directory = path.join(FILES_DIR, name)
    const entriesDir = entriesDirectory(directory)
    let names = []
    try {
      names = fs.readdirSync(entriesDir)
    } catch {
      continue
    }
    for (const entryName of names) {
      if (!entryName.endsWith(".blob")) continue
      const file = path.join(entriesDir, entryName)
      try {
        const stat = fs.statSync(file)
        files.push({
          file,
          meta: `${file.slice(0, -".blob".length)}.json`,
          at: stat.mtimeMs,
          size: stat.size,
        })
      } catch {
        // Vanished mid-scan.
      }
    }
  }
  const limit = config.maxWorkspaceMb * 1024 * 1024
  let total = files.reduce((sum, file) => sum + file.size, 0)
  if (total > limit) {
    files.sort((left, right) => left.at - right.at)
    for (const file of files) {
      if (total <= limit) break
      try {
        fs.unlinkSync(file.file)
      } catch {
        // Already gone.
      }
      try {
        fs.unlinkSync(file.meta)
      } catch {
        // Already gone.
      }
      total -= file.size
    }
  }
  try {
    writeFileAtomic(PRUNE_MARKER, String(Date.now()), 0o600)
  } catch {
    // Best effort.
  }
}

function recordSnapshot(rel, buffer, options) {
  const config = options.config || readConfig()
  if (!config.enabled) return null
  if (!Buffer.isBuffer(buffer)) buffer = Buffer.from(buffer)
  if (buffer.length > config.maxFileKb * 1024) return null
  const kind = KINDS.has(options.kind) ? options.kind : "save"
  const source = SOURCES.has(options.source) ? options.source : "system"
  const directory = ensurePathDirectory(rel)
  const digest = sha256(buffer)
  const entries = listEntryMeta(directory)
  const last = entries[0]

  if (last && last.hash === digest) {
    // The version is already stored. A delete still needs a tombstone, and a
    // rename still needs its event, even when the bytes did not change.
    if (
      (kind === "delete" && last.kind !== "delete") ||
      (kind === "rename" && last.kind !== "rename")
    ) {
      // Fall through and record the event.
    } else {
      return last
    }
  }

  if (
    options.mergeable !== false &&
    config.mergeWindowSeconds > 0 &&
    last &&
    last.mergeable === true &&
    last.kind === kind &&
    Date.now() - last.at <= config.mergeWindowSeconds * 1000
  ) {
    removeEntryFiles(directory, last.id)
  }

  const id = `${Date.now().toString(36)}-${crypto.randomBytes(4).toString("hex")}`
  const at = Date.now()
  const mode = typeof options.mode === "number" ? options.mode & 0o777 : 0o644
  const entry = {
    id,
    path: rel,
    at,
    kind,
    source,
    size: buffer.length,
    hash: digest,
    binary: looksBinary(buffer),
    mode,
    mergeable: options.mergeable !== false,
  }
  writeFileAtomic(entryBlobFile(directory, id), buffer, 0o600)
  writeJsonAtomic(entryMetaFile(directory, id), entry)
  updateMeta(directory, rel, entry)
  prunePath(directory, rel, config)
  pruneWorkspace(config)
  return entry
}

function readCurrent(rel, config) {
  const { abs } = resolveRelative(rel)
  const stat = lstatOrNull(abs)
  if (!stat) return { exists: false, buffer: null }
  if (stat.isDirectory()) return { exists: true, buffer: null, note: "This path is a folder." }
  if (stat.isSymbolicLink()) {
    return { exists: true, buffer: null, note: "Symbolic links are not tracked." }
  }
  if (stat.size > config.maxFileKb * 1024) {
    return {
      exists: true,
      buffer: null,
      note: `The current file is larger than the ${Math.round(config.maxFileKb / 1024)} MB history limit.`,
    }
  }
  return { exists: true, buffer: fs.readFileSync(abs), mode: stat.mode & 0o777 }
}

function writeWorkspaceFile(abs, buffer, mode) {
  const directory = path.dirname(abs)
  ensureDir(directory, 0o755)
  const tmp = path.join(
    directory,
    `.n8code-write-${process.pid}-${crypto.randomBytes(4).toString("hex")}`,
  )
  try {
    fs.writeFileSync(tmp, buffer, { mode })
    try {
      fs.chmodSync(tmp, mode & 0o777)
    } catch {
      // Best effort.
    }
    try {
      fs.renameSync(tmp, abs)
    } catch (error) {
      const code = error?.code
      if (code !== "EBUSY" && code !== "EXDEV" && code !== "EPERM") throw error
      // A single-file bind mount or a filesystem without replace-rename falls
      // back to an in-place write; the file is still saved, just not atomically.
      fs.writeFileSync(abs, buffer, { mode })
      try {
        fs.unlinkSync(tmp)
      } catch {
        // Already gone.
      }
    }
  } finally {
    try {
      fs.unlinkSync(tmp)
    } catch {
      // The rename consumed it.
    }
  }
}

/* ------------------------------------------------------------------ */
/* Diff                                                                */
/* ------------------------------------------------------------------ */

function splitLines(text) {
  const lines = text.split("\n")
  if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop()
  return lines
}

function diffCore(oldLines, newLines) {
  const n = oldLines.length
  const m = newLines.length
  if (n === 0) return newLines.map((text) => ({ type: "+", text }))
  if (m === 0) return oldLines.map((text) => ({ type: "-", text }))
  if (n * m > 250_000) {
    return [
      ...oldLines.map((text) => ({ type: "-", text })),
      ...newLines.map((text) => ({ type: "+", text })),
    ]
  }
  const table = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1))
  for (let i = n - 1; i >= 0; i -= 1) {
    for (let j = m - 1; j >= 0; j -= 1) {
      table[i][j] =
        oldLines[i] === newLines[j]
          ? table[i + 1][j + 1] + 1
          : Math.max(table[i + 1][j], table[i][j + 1])
    }
  }
  const ops = []
  let i = 0
  let j = 0
  while (i < n && j < m) {
    if (oldLines[i] === newLines[j]) {
      ops.push({ type: " ", text: oldLines[i] })
      i += 1
      j += 1
    } else if (table[i + 1][j] >= table[i][j + 1]) {
      ops.push({ type: "-", text: oldLines[i] })
      i += 1
    } else {
      ops.push({ type: "+", text: newLines[j] })
      j += 1
    }
  }
  while (i < n) {
    ops.push({ type: "-", text: oldLines[i] })
    i += 1
  }
  while (j < m) {
    ops.push({ type: "+", text: newLines[j] })
    j += 1
  }
  return ops
}

function lineOps(oldText, newText) {
  const oldLines = splitLines(oldText)
  const newLines = splitLines(newText)
  let prefix = 0
  while (
    prefix < oldLines.length &&
    prefix < newLines.length &&
    oldLines[prefix] === newLines[prefix]
  ) {
    prefix += 1
  }
  let suffix = 0
  while (
    suffix < oldLines.length - prefix &&
    suffix < newLines.length - prefix &&
    oldLines[oldLines.length - 1 - suffix] === newLines[newLines.length - 1 - suffix]
  ) {
    suffix += 1
  }
  const ops = []
  for (let index = 0; index < prefix; index += 1) {
    ops.push({ type: " ", text: oldLines[index] })
  }
  const oldMiddle = oldLines.slice(prefix, oldLines.length - suffix)
  const newMiddle = newLines.slice(prefix, newLines.length - suffix)
  ops.push(...diffCore(oldMiddle, newMiddle))
  for (let index = oldLines.length - suffix; index < oldLines.length; index += 1) {
    ops.push({ type: " ", text: oldLines[index] })
  }
  return ops
}

function unifiedDiff(oldText, newText, fromLabel, toLabel, context = 3) {
  const ops = lineOps(oldText, newText)
  const changed = []
  for (let index = 0; index < ops.length; index += 1) {
    if (ops[index].type !== " ") changed.push(index)
  }
  if (changed.length === 0) return ""
  const groups = []
  for (const index of changed) {
    const last = groups[groups.length - 1]
    if (last && index - last.end <= context * 2) last.end = index
    else groups.push({ start: index, end: index })
  }
  const out = [`--- ${fromLabel}`, `+++ ${toLabel}`]
  for (const group of groups) {
    const start = Math.max(0, group.start - context)
    const end = Math.min(ops.length, group.end + context + 1)
    let oldLine = 1
    let newLine = 1
    for (let index = 0; index < start; index += 1) {
      if (ops[index].type !== "+") oldLine += 1
      if (ops[index].type !== "-") newLine += 1
    }
    const slice = ops.slice(start, end)
    const oldCount = slice.filter((op) => op.type !== "+").length
    const newCount = slice.filter((op) => op.type !== "-").length
    out.push(`@@ -${oldLine},${oldCount} +${newLine},${newCount} @@`)
    for (const op of slice) out.push(`${op.type}${op.text}`)
  }
  return `${out.join("\n")}\n`
}

/* ------------------------------------------------------------------ */
/* Commands                                                            */
/* ------------------------------------------------------------------ */

const MAX_STDIN_BYTES = 16 * 1024 * 1024

async function readStdin() {
  const chunks = []
  let total = 0
  for await (const chunk of process.stdin) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
    total += buffer.length
    if (total > MAX_STDIN_BYTES) {
      throw new Error("The file upload is too large")
    }
    chunks.push(buffer)
  }
  return Buffer.concat(chunks)
}

function commandVersion() {
  const config = readConfig()
  return {
    ok: true,
    supported: true,
    version: VERSION,
    enabled: config.enabled,
    watch: config.watch,
  }
}

async function commandSave(args) {
  const config = readConfig()
  const { abs, rel } = resolveRelative(args.path)
  const source = SOURCES.has(args.source) ? args.source : "editor"
  const content = await readStdin()
  const expected = Number(args.bytes)
  if (Number.isFinite(expected) && expected >= 0 && content.length !== expected) {
    throw new Error("Incomplete file upload")
  }
  const stat = lstatOrNull(abs)
  if (stat?.isDirectory()) throw new Error("Cannot save a folder")
  if (stat?.isSymbolicLink()) {
    // Keep the symlink itself; write through it and skip history because a
    // snapshot restore would replace the link with a regular file. The real
    // target must still be inside the workspace.
    let target = abs
    try {
      target = fs.realpathSync(abs)
    } catch {
      throw new Error("The symbolic link target does not exist")
    }
    if (target !== WORKSPACE_ROOT && !target.startsWith(WORKSPACE_ROOT + path.sep)) {
      throw new Error("The symbolic link escapes the workspace")
    }
    fs.writeFileSync(target, content)
    return {
      ok: true,
      saved: true,
      unchanged: false,
      entry: null,
      warning: "Symbolic links are saved but not versioned.",
    }
  }
  const mode = stat ? stat.mode & 0o777 : 0o644
  const old =
    stat && stat.size <= config.maxFileKb * 1024 ? fs.readFileSync(abs) : null
  let warning = null
  let entry = null
  let unchanged = false
  let lockHeld = false

  if (config.enabled) {
    lockHeld = acquireSaveLock(rel)
  }

  try {
    if (config.enabled) {
      try {
        if (old?.equals(content)) {
          unchanged = true
        } else {
          if (old) {
            recordSnapshot(rel, old, {
              kind: "before",
              source,
              mergeable: false,
              mode,
              config,
            })
          }
          entry = recordSnapshot(rel, content, {
            kind: "save",
            source,
            mergeable: true,
            mode,
            config,
          })
        }
      } catch (error) {
        warning = `History snapshot failed: ${error instanceof Error ? error.message : String(error)}`
      }
    }

    if (!unchanged) writeWorkspaceFile(abs, content, mode)
    return { ok: true, saved: true, unchanged, entry, warning }
  } finally {
    if (lockHeld) releaseSaveLock(lockHeld)
  }
}

function commandRecord(args) {
  const config = readConfig()
  const { abs, rel } = resolveRelative(args.path)
  const source = SOURCES.has(args.source) ? args.source : "watch"
  const kind = KINDS.has(args.kind) ? args.kind : "external"
  const stat = lstatOrNull(abs)
  if (!stat || stat.isDirectory() || stat.isSymbolicLink()) {
    return { ok: true, entry: null, skipped: "not-a-file" }
  }
  if (stat.size > config.maxFileKb * 1024) {
    return { ok: true, entry: null, skipped: "too-large" }
  }
  const entry = recordSnapshot(rel, fs.readFileSync(abs), {
    kind,
    source,
    mergeable: false,
    mode: stat.mode & 0o777,
    config,
  })
  return { ok: true, entry }
}

function walkFiles(relPrefix, config, visit, budget) {
  let visited = 0
  const walk = (abs, rel) => {
    if (visited >= budget) return
    let stat
    try {
      stat = fs.lstatSync(abs)
    } catch {
      return
    }
    if (stat.isSymbolicLink()) return
    if (stat.isDirectory()) {
      if (shouldIgnore(rel, config, true)) return
      let names = []
      try {
        names = fs.readdirSync(abs)
      } catch {
        return
      }
      for (const name of names) {
        walk(path.join(abs, name), rel ? `${rel}/${name}` : name)
        if (visited >= budget) return
      }
      return
    }
    if (!stat.isFile()) return
    if (shouldIgnore(rel, config, false)) return
    visited += 1
    visit(abs, rel, stat)
  }
  walk(path.join(WORKSPACE_ROOT, relPrefix), relPrefix)
}

function commandDelete(args) {
  const config = readConfig()
  const { abs, rel } = resolveRelative(args.path)
  const source = SOURCES.has(args.source) ? args.source : "explorer"
  const stat = lstatOrNull(abs)
  if (!stat) return { ok: true, entries: 0, skipped: 0 }
  if (stat.isSymbolicLink()) {
    return { ok: true, entries: 0, skipped: 1 }
  }
  if (!stat.isDirectory()) {
    if (stat.size > config.maxFileKb * 1024) {
      return { ok: true, entries: 0, skipped: 1 }
    }
    recordSnapshot(rel, fs.readFileSync(abs), {
      kind: "delete",
      source,
      mergeable: false,
      mode: stat.mode & 0o777,
      config,
    })
    return { ok: true, entries: 1, skipped: 0 }
  }
  let entries = 0
  let skipped = 0
  walkFiles(
    rel,
    config,
    (fileAbs, fileRel, fileStat) => {
      if (fileStat.size > config.maxFileKb * 1024) {
        skipped += 1
        return
      }
      recordSnapshot(fileRel, fs.readFileSync(fileAbs), {
        kind: "delete",
        source,
        mergeable: false,
        mode: fileStat.mode & 0o777,
        config,
      })
      entries += 1
    },
    MAX_DELETE_TREE_FILES,
  )
  return { ok: true, entries, skipped }
}

function mergeHistoryDirectory(sourceDir, targetDir, nextPath) {
  if (sourceDir === targetDir) return
  ensureDir(entriesDirectory(targetDir), 0o700)
  let names = []
  try {
    names = fs.readdirSync(entriesDirectory(sourceDir))
  } catch {
    names = []
  }
  for (const name of names) {
    const source = path.join(entriesDirectory(sourceDir), name)
    const target = path.join(entriesDirectory(targetDir), name)
    if (pathExists(target)) {
      // The same millisecond produced the same id in both folders; keep the
      // target version and drop the duplicate pair.
      try {
        fs.unlinkSync(source)
      } catch {
        // Already gone.
      }
      continue
    }
    try {
      fs.renameSync(source, target)
    } catch {
      // Skip a file that vanished.
    }
  }
  for (const name of fs.readdirSync(entriesDirectory(targetDir))) {
    if (!name.endsWith(".json")) continue
    const file = path.join(entriesDirectory(targetDir), name)
    const entry = readJson(file)
    if (!entry) continue
    entry.path = nextPath
    writeJsonAtomic(file, entry)
  }
  const entries = listEntryMeta(targetDir)
  const previous = readJson(metaFile(targetDir)) || {}
  writeJsonAtomic(metaFile(targetDir), {
    version: 1,
    ...previous,
    path: nextPath,
    updatedAt: Date.now(),
    ...(entries[0] ? { last: entrySummary(entries[0]) } : {}),
  })
  try {
    fs.rmSync(sourceDir, { recursive: true, force: true })
  } catch {
    // Already gone.
  }
}

function commandRename(args) {
  const config = readConfig()
  const from = resolveRelative(args.from).rel
  const to = resolveRelative(args.to).rel
  let moved = 0
  let names = []
  try {
    names = fs.readdirSync(FILES_DIR)
  } catch {
    names = []
  }
  for (const name of names) {
    const directory = path.join(FILES_DIR, name)
    const meta = readJson(metaFile(directory))
    if (!meta?.path) continue
    if (meta.path !== from && !meta.path.startsWith(`${from}/`)) continue
    const nextPath = `${to}${meta.path.slice(from.length)}`
    mergeHistoryDirectory(directory, pathDirectory(nextPath), nextPath)
    moved += 1
  }
  let entry = null
  const target = lstatOrNull(resolveRelative(to).abs)
  if (
    config.enabled &&
    target?.isFile() &&
    target.size <= config.maxFileKb * 1024
  ) {
    entry = recordSnapshot(to, fs.readFileSync(resolveRelative(to).abs), {
      kind: "rename",
      source: "explorer",
      mergeable: false,
      mode: target.mode & 0o777,
      config,
    })
  }
  return { ok: true, moved, entry }
}

function commandList(args) {
  const config = readConfig()
  const { abs, rel } = resolveRelative(args.path)
  const limit = clampInt(args.limit, 1, 500, config.maxEntries)
  if (!config.enabled) {
    return { supported: true, enabled: false, entries: [] }
  }
  const directory = pathDirectory(rel)
  if (pathExists(directory)) prunePath(directory, rel, config)
  const stat = lstatOrNull(abs)
  let currentHash = null
  if (stat?.isFile() && stat.size <= config.maxFileKb * 1024) {
    currentHash = sha256(fs.readFileSync(abs))
  }
  const entries = listEntryMeta(directory)
    .slice(0, limit)
    .map((entry) => ({ ...entry, current: entry.hash === currentHash }))
  return { supported: true, enabled: true, entries }
}

function commandRecent(args) {
  const config = readConfig()
  if (!config.enabled) return { supported: true, entries: [] }
  const limit = clampInt(args.limit, 1, 200, 40)
  const prefix = typeof args.prefix === "string" ? args.prefix.replace(/^\/+|\/+$/g, "") : ""
  let names = []
  try {
    names = fs.readdirSync(FILES_DIR)
  } catch {
    return { supported: true, entries: [] }
  }
  const entries = []
  for (const name of names) {
    const meta = readJson(path.join(FILES_DIR, name, "meta.json"))
    if (!meta?.last || !meta.path) continue
    if (prefix && meta.path !== prefix && !meta.path.startsWith(`${prefix}/`)) continue
    const stat = lstatOrNull(path.join(WORKSPACE_ROOT, meta.path))
    entries.push({
      ...meta.last,
      path: meta.path,
      deleted: !stat,
    })
  }
  entries.sort((left, right) => right.at - left.at)
  return { supported: true, entries: entries.slice(0, limit) }
}

function commandDiff(args) {
  const config = readConfig()
  const { rel } = resolveRelative(args.path)
  const directory = pathDirectory(rel)
  const entry = readJson(entryMetaFile(directory, String(args.entry || "")))
  if (!entry) throw new Error("That version is no longer available")
  const snapshot = fs.readFileSync(entryBlobFile(directory, entry.id))
  const current = readCurrent(rel, config)
  if (
    (current.exists && !current.buffer) ||
    looksBinary(snapshot) ||
    (current.buffer && looksBinary(current.buffer))
  ) {
    return {
      supported: true,
      binary: current.buffer ? looksBinary(current.buffer) : looksBinary(snapshot),
      diff: "",
      currentExists: current.exists,
      ...(current.note ? { note: current.note } : {}),
    }
  }
  const label = `${rel.replace(/\n/g, " ")} @ ${new Date(entry.at).toISOString()}`
  const currentLabel = `${rel.replace(/\n/g, " ")} (current)`
  let diff = unifiedDiff(
    snapshot.toString("utf8"),
    current.buffer ? current.buffer.toString("utf8") : "",
    label,
    currentLabel,
  )
  if (diff.length > MAX_DIFF_BYTES) {
    diff = `${diff.slice(0, MAX_DIFF_BYTES)}\n... diff truncated ...\n`
  }
  return {
    supported: true,
    binary: false,
    diff,
    currentExists: current.exists,
    ...(current.note ? { note: current.note } : {}),
  }
}

function commandRestore(args) {
  const config = readConfig()
  const { abs, rel } = resolveRelative(args.path)
  const directory = pathDirectory(rel)
  const entry = readJson(entryMetaFile(directory, String(args.entry || "")))
  if (!entry) throw new Error("That version is no longer available")
  const content = fs.readFileSync(entryBlobFile(directory, entry.id))
  const stat = lstatOrNull(abs)
  if (stat?.isDirectory()) throw new Error("That path is a folder")
  if (stat?.isSymbolicLink()) throw new Error("Refusing to restore through a symbolic link")
  const mode = stat ? stat.mode & 0o777 : entry.mode || 0o644
  let restored = null
  let lockHeld = false
  if (config.enabled) {
    lockHeld = acquireSaveLock(rel)
  }
  try {
    if (config.enabled) {
      try {
        if (stat && stat.size <= config.maxFileKb * 1024) {
          const current = fs.readFileSync(abs)
          if (!current.equals(content)) {
            recordSnapshot(rel, current, {
              kind: "before",
              source: "restore",
              mergeable: false,
              mode,
              config,
            })
          }
        }
        // Record the restored version before writing so the watcher sees a match.
        restored = recordSnapshot(rel, content, {
          kind: "restore",
          source: "restore",
          mergeable: false,
          mode,
          config,
        })
      } catch {
        // A history failure must not block the restore.
      }
    }
    writeWorkspaceFile(abs, content, mode)
    return { ok: true, entry: restored }
  } finally {
    if (lockHeld) releaseSaveLock(lockHeld)
  }
}

function commandForget(args) {
  const { rel } = resolveRelative(args.path)
  const directory = pathDirectory(rel)
  const id = String(args.entry || "")
  if (!/^[a-z0-9-]+$/i.test(id)) throw new Error("Invalid history entry")
  const existed = pathExists(entryMetaFile(directory, id))
  removeEntryFiles(directory, id)
  const remaining = listEntryMeta(directory)
  if (remaining.length === 0) {
    try {
      fs.rmSync(directory, { recursive: true, force: true })
    } catch {
      // Already gone.
    }
  } else {
    updateMeta(directory, rel, remaining[0])
  }
  return { ok: true, cleared: existed ? 1 : 0 }
}

function commandClear(args) {
  let cleared = 0
  if (args.path) {
    const { rel } = resolveRelative(args.path)
    const directory = pathDirectory(rel)
    if (pathExists(directory)) {
      fs.rmSync(directory, { recursive: true, force: true })
      cleared = 1
    }
    return { ok: true, cleared }
  }
  const prefix =
    typeof args.prefix === "string" ? args.prefix.replace(/^\/+|\/+$/g, "") : ""
  let names = []
  try {
    names = fs.readdirSync(FILES_DIR)
  } catch {
    return { ok: true, cleared: 0 }
  }
  for (const name of names) {
    const directory = path.join(FILES_DIR, name)
    const meta = readJson(metaFile(directory))
    if (prefix && (!meta?.path || (meta.path !== prefix && !meta.path.startsWith(`${prefix}/`)))) {
      continue
    }
    fs.rmSync(directory, { recursive: true, force: true })
    cleared += 1
  }
  return { ok: true, cleared }
}

function commandConfig() {
  return { supported: true, config: readConfig() }
}

function commandConfigSet(args) {
  const current = readConfig()
  let patch = {}
  if (typeof args.json === "string") {
    try {
      patch = JSON.parse(args.json)
    } catch {
      throw new Error("Invalid history settings payload")
    }
  } else {
    patch = { ...args }
    delete patch._
  }
  const config = sanitizeConfig(patch, current)
  writeConfig(config)
  return { supported: true, config }
}

/* ------------------------------------------------------------------ */
/* Watcher                                                             */
/* ------------------------------------------------------------------ */

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}

function matchPattern(value, pattern) {
  if (!pattern) return false
  if (pattern.includes("*")) {
    const regex = new RegExp(
      `^${pattern.split("*").map(escapeRegExp).join(".*")}$`,
    )
    return regex.test(value)
  }
  return value === pattern
}

function shouldIgnore(rel, config, directory = false) {
  const excludes = config.watchExclude || []
  const normalized = rel.replace(/^\/+|\/+$/g, "")
  if (!normalized) return false
  for (const pattern of excludes) {
    if (
      normalized === pattern ||
      normalized.startsWith(`${pattern}/`) ||
      (!pattern.includes("/") && normalized.split("/").some((part) => matchPattern(part, pattern)))
    ) {
      return true
    }
  }
  const parts = normalized.split("/")
  // Atomic write temp files are never history candidates.
  if (parts.some((part) => part.startsWith(".n8code-write-"))) return true
  if (directory) return false
  return false
}

function handleWatchedPath(rel, config) {
  if (!config.enabled || !config.watch) return
  if (shouldIgnore(rel, config)) return
  let resolved
  try {
    resolved = resolveRelative(rel)
  } catch {
    return
  }
  // A save writes the file immediately after recording it. Ignore the
  // watcher event for the same path while that short-lived lock is active so
  // the save cannot be recorded twice.
  const lock = readJson(SAVE_LOCK)
  if (
    lock &&
    typeof lock.at === "number" &&
    typeof lock.path === "string" &&
    Date.now() - lock.at < 30_000 &&
    (lock.path === resolved.rel ||
      lock.path.startsWith(`${resolved.rel}/`) ||
      resolved.rel.startsWith(`${lock.path}/`))
  ) {
    return
  }
  const stat = lstatOrNull(resolved.abs)
  if (!stat) {
    const directory = pathDirectory(resolved.rel)
    const entries = listEntryMeta(directory)
    const last = entries[0]
    if (!last || last.kind === "delete") return
    let content
    try {
      content = fs.readFileSync(entryBlobFile(directory, last.id))
    } catch {
      return
    }
    recordSnapshot(resolved.rel, content, {
      kind: "delete",
      source: "watch",
      mergeable: false,
      mode: last.mode,
      config,
    })
    return
  }
  if (!stat.isFile() || stat.isSymbolicLink()) return
  if (stat.size > config.maxFileKb * 1024) return
  const content = fs.readFileSync(resolved.abs)
  const entries = listEntryMeta(pathDirectory(resolved.rel))
  if (entries[0]?.hash === sha256(content)) return
  recordSnapshot(resolved.rel, content, {
    kind: "external",
    source: "watch",
    // Never merge watcher snapshots: the previous entry is the only copy of
    // the content written by an agent or terminal command.
    mergeable: false,
    mode: stat.mode & 0o777,
    config,
  })
  log(`recorded external change ${resolved.rel}`)
}

function commandWatch() {
  let watcher = null
  let pollTimer = null
  let pollSnapshot = null
  let lastSignature = ""
  let stopped = false
  const pending = new Map()

  const clearPending = () => {
    for (const timer of pending.values()) clearTimeout(timer)
    pending.clear()
  }

  const stopWatcher = () => {
    clearPending()
    if (watcher) {
      try {
        watcher.close()
      } catch {
        // Already closed.
      }
      watcher = null
    }
  }

  const stopPolling = () => {
    if (pollTimer) clearInterval(pollTimer)
    pollTimer = null
    pollSnapshot = null
  }

  const schedule = (rel, config) => {
    if (shouldIgnore(rel, config)) return
    const previous = pending.get(rel)
    if (previous) clearTimeout(previous)
    const timer = setTimeout(() => {
      pending.delete(rel)
      try {
        handleWatchedPath(rel, readConfig())
      } catch (error) {
        logError(error)
      }
    }, 800)
    pending.set(rel, timer)
  }

  const startPolling = () => {
    if (pollTimer) return
    log("falling back to polling the workspace")
    const scan = () => {
      const scanConfig = readConfig()
      const next = new Map()
      let count = 0
      walkFiles(
        "",
        scanConfig,
        (_abs, rel, stat) => {
          count += 1
          next.set(rel, { mtimeMs: stat.mtimeMs, size: stat.size })
        },
        MAX_WALK_FILES,
      )
      if (pollSnapshot) {
        for (const [rel, info] of next) {
          const previous = pollSnapshot.get(rel)
          if (
            !previous ||
            previous.mtimeMs !== info.mtimeMs ||
            previous.size !== info.size
          ) {
            schedule(rel, scanConfig)
          }
        }
        for (const rel of pollSnapshot.keys()) {
          if (!next.has(rel)) schedule(rel, scanConfig)
        }
      }
      pollSnapshot = next
      if (count >= MAX_WALK_FILES) log("workspace scan hit the file limit")
    }
    try {
      scan()
    } catch (error) {
      logError(error)
    }
    // The poller is a fallback for filesystems without recursive inotify and
    // walks up to MAX_WALK_FILES entries; 15s keeps that cheap.
    pollTimer = setInterval(() => {
      try {
        scan()
      } catch (error) {
        logError(error)
      }
    }, 15_000)
  }

  const startWatcher = (signature) => {
    lastSignature = signature
    try {
      watcher = fs.watch(
        WORKSPACE_ROOT,
        { recursive: true, persistent: true },
        (_event, filename) => {
          if (!filename) return
          const rel = String(filename).replace(/\\/g, "/")
          schedule(rel, readConfig())
        },
      )
      watcher.on("error", (error) => {
        logError(error)
        stopWatcher()
        startPolling()
      })
      log(`watching ${WORKSPACE_ROOT}`)
    } catch (error) {
      logError(error)
      startPolling()
    }
  }

  const tick = () => {
    if (stopped) return
    const config = readConfig()
    const signature = JSON.stringify(config.watchExclude)
    if (!config.enabled || !config.watch) {
      stopWatcher()
      stopPolling()
    } else {
      if (pollTimer) {
        // Polling already handles config by re-reading inside each scan.
      } else {
        if (watcher && signature !== lastSignature) stopWatcher()
        if (!watcher) startWatcher(signature)
      }
    }
    setTimeout(tick, 5000)
  }

  log(`watcher started for ${WORKSPACE_ROOT}`)
  tick()

  const shutdown = () => {
    stopped = true
    stopWatcher()
    stopPolling()
    process.exit(0)
  }
  process.on("SIGTERM", shutdown)
  process.on("SIGINT", shutdown)
}

/* ------------------------------------------------------------------ */
/* Main                                                                */
/* ------------------------------------------------------------------ */

async function main() {
  const args = parseArgs(process.argv.slice(2))
  const command = args._[0] || "help"
  // A broken history store must not prevent file saves: `save` records
  // snapshots best-effort and still writes the workspace file below.
  try {
    ensureRoot()
  } catch {
    // Commands that need history will report their own error/warning.
  }

  switch (command) {
    case "version":
    case "probe":
      return commandVersion()
    case "save":
      return commandSave(args)
    case "record":
      return commandRecord(args)
    case "delete":
      return commandDelete(args)
    case "rename":
      return commandRename(args)
    case "list":
      return commandList(args)
    case "recent":
      return commandRecent(args)
    case "diff":
      return commandDiff(args)
    case "restore":
      return commandRestore(args)
    case "forget":
      return commandForget(args)
    case "clear":
      return commandClear(args)
    case "config":
      return commandConfig()
    case "config-set":
      return commandConfigSet(args)
    case "watch":
      commandWatch()
      // The watcher owns the process lifetime; resolve only on SIGTERM.
      return new Promise(() => {})
    default:
      return {
        ok: true,
        version: VERSION,
        usage: [
          "save --path <rel> --source <source>  (content on stdin)",
          "record --path <rel> [--source watch] [--kind external]",
          "delete --path <rel> [--source explorer]",
          "rename --from <rel> --to <rel>",
          "list --path <rel> [--limit n]",
          "recent [--prefix project] [--limit n]",
          "diff --path <rel> --entry <id>",
          "restore --path <rel> --entry <id>",
          "forget --path <rel> --entry <id>",
          "clear [--path <rel>] [--prefix project]",
          "config | config-set --json <json>",
          "watch",
        ],
      }
  }
}

main()
  .then((result) => {
    process.stdout.write(`${JSON.stringify(result)}\n`)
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
