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

