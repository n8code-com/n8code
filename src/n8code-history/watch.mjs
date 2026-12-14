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

  const startPolling = (config) => {
    if (pollTimer) return
    log("falling back to polling the workspace")
    const scan = () => {
      const scanConfig = readConfig()
      const next = new Map()
      let count = 0
      walkFiles(
        "",
        scanConfig,
        (abs, rel, stat) => {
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

  const startWatcher = (config, signature) => {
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
        startPolling(readConfig())
      })
      log(`watching ${WORKSPACE_ROOT}`)
    } catch (error) {
      logError(error)
      startPolling(config)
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
        if (!watcher) startWatcher(config, signature)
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

