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
  ensureRoot()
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
    try {
      writeJsonAtomic(SAVE_LOCK, { path: rel, at: Date.now() })
      lockHeld = true
    } catch {
      // Locking is best effort; a failed lock only allows a watcher duplicate.
    }
  }

  try {
    if (config.enabled) {
      try {
        if (old && old.equals(content)) {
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
    if (lockHeld) {
      try {
        fs.unlinkSync(SAVE_LOCK)
      } catch {
        // Already gone.
      }
    }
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
    try {
      writeJsonAtomic(SAVE_LOCK, { path: rel, at: Date.now() })
      lockHeld = true
    } catch {
      // Locking is best effort.
    }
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
    if (lockHeld) {
      try {
        fs.unlinkSync(SAVE_LOCK)
      } catch {
        // Already gone.
      }
    }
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

