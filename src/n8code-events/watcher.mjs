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
