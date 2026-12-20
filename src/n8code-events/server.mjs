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
