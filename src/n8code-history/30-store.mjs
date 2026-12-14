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
          meta: file.slice(0, -".blob".length) + ".json",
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
      const code = error && error.code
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

