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

