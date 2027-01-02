import {
  inspectClientInfo,
  normalizeInspectPath,
  readLimitedBody,
  sanitizeSessionId,
} from "./inspect-util.mjs"

const MAX_REPLAY_BODY = 512 * 1024
const MAX_REPLAY_EVENTS = 200
const MAX_REPLAY_EVENT_BYTES = 520_000
const REPLAY_QUEUE_MAX_BYTES = 2 * 1024 * 1024
const INSPECT_INGEST_PATH = "/api/sites/inspect/ingest"
const INSPECT_WS_PATH = "/api/sites/inspect/stream"

/**
 * Replay collector: bounded queue, batch flush and the live WebSocket that
 * streams replay events to the control plane while a session is running.
 */
export function createReplayCollector({
  getConfig,
  replayActive,
  sendInspectNotFound,
  log,
}) {
  const replayQueue = []
  let replayQueueBytes = 0
  let replayTimer = null
  let replayFlushing = false
  let replayRetryAt = 0
  const replaySeqBySession = new Map()
  let liveSocket = null
  let liveReconnectTimer = null
  let liveBackoffMs = 5000
  let liveClosed = false

  function inspectLiveSocketUrl() {
    try {
      const url = new URL(getConfig().inspect.endpoint)
      url.protocol = url.protocol === "https:" ? "wss:" : "ws:"
      url.pathname = INSPECT_WS_PATH
      url.search = `?token=${encodeURIComponent(getConfig().inspect.token)}`
      return url.toString()
    } catch {
      return ""
    }
  }

  function scheduleInspectLiveReconnect() {
    if (liveClosed || liveReconnectTimer || !replayActive()) return
    if (typeof WebSocket === "undefined") return
    liveReconnectTimer = setTimeout(() => {
      liveReconnectTimer = null
      connectInspectLive()
    }, liveBackoffMs)
    if (typeof liveReconnectTimer.unref === "function") liveReconnectTimer.unref()
    liveBackoffMs = Math.min(30_000, Math.round(liveBackoffMs * 1.5))
  }

  function connectInspectLive() {
    if (liveClosed || !replayActive() || typeof WebSocket === "undefined") return
    if (liveSocket && (liveSocket.readyState === 0 || liveSocket.readyState === 1)) return
    const url = inspectLiveSocketUrl()
    if (!url) return
    try {
      const socket = new WebSocket(url)
      liveSocket = socket
      socket.addEventListener("open", () => {
        liveBackoffMs = 5000
      })
      socket.addEventListener("close", () => {
        if (liveSocket === socket) liveSocket = null
        scheduleInspectLiveReconnect()
      })
      socket.addEventListener("error", () => {
        try {
          socket.close()
        } catch {
          // already closed
        }
      })
    } catch {
      scheduleInspectLiveReconnect()
    }
  }

  function sendLiveReplay(message) {
    if (!replayActive()) return
    if (liveSocket?.readyState !== 1) {
      connectInspectLive()
      return
    }
    if (liveSocket.bufferedAmount > 1_500_000) return
    try {
      liveSocket.send(JSON.stringify(message))
    } catch {
      // Live is best-effort; the replay queue still uploads the session.
    }
  }

  function scheduleReplayFlush(delay) {
    if (replayTimer || !getConfig().inspect) return
    replayTimer = setTimeout(() => {
      replayTimer = null
      void flushReplay()
    }, delay)
    if (typeof replayTimer.unref === "function") replayTimer.unref()
  }

  function enqueueReplay(events) {
    for (const event of events) {
      let size = 0
      try {
        size = JSON.stringify(event).length
      } catch {
        continue
      }
      replayQueue.push({ event, size })
      replayQueueBytes += size
    }
    while (replayQueueBytes > REPLAY_QUEUE_MAX_BYTES && replayQueue.length > 1) {
      const dropped = replayQueue.shift()
      replayQueueBytes -= dropped.size
    }
    scheduleReplayFlush(3000)
  }

  async function flushReplay() {
    if (replayFlushing || !getConfig().inspect || replayQueue.length === 0) return
    const nowMs = Date.now()
    if (nowMs < replayRetryAt) {
      scheduleReplayFlush(Math.min(60_000, replayRetryAt - nowMs + 500))
      return
    }
    replayFlushing = true
    const batch = []
    let bytes = 0
    for (const entry of replayQueue) {
      if (batch.length >= 80 || (batch.length > 0 && bytes + entry.size > 400_000)) break
      batch.push(entry)
      bytes += entry.size
    }
    try {
      const response = await fetch(`${getConfig().inspect.endpoint}${INSPECT_INGEST_PATH}`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-n8code-site-token": getConfig().inspect.token,
        },
        body: JSON.stringify({
          siteId: getConfig().siteId,
          events: batch.map((entry) => entry.event),
        }),
        signal: AbortSignal.timeout(15_000),
      })
      if (!response.ok) throw new Error(`ingest answered ${response.status}`)
      replayQueue.splice(0, batch.length)
      replayQueueBytes = Math.max(0, replayQueueBytes - bytes)
      replayRetryAt = 0
    } catch (error) {
      replayRetryAt = Date.now() + 30_000
      log(`replay flush failed: ${error.message}`)
    } finally {
      replayFlushing = false
    }
    if (replayQueue.length > 0) scheduleReplayFlush(replayQueueBytes > 400_000 ? 500 : 3000)
  }

  async function handleInspectReplayCollect(req, res) {
    if (!replayActive()) return sendInspectNotFound(res)
    let body
    try {
      body = await readLimitedBody(req, MAX_REPLAY_BODY)
    } catch (error) {
      res.statusCode = error && error.code === "TOO_LARGE" ? 413 : 400
      res.setHeader("Content-Type", "text/plain; charset=utf-8")
      res.setHeader("Cache-Control", "no-store")
      res.end("Bad request")
      return
    }
    let payload
    try {
      payload = JSON.parse(body.toString("utf8"))
    } catch {
      payload = null
    }
    const sid = sanitizeSessionId(payload?.sid)
    if (!payload || !sid || !Array.isArray(payload.events)) {
      res.statusCode = 204
      res.setHeader("Cache-Control", "no-store")
      res.end()
      return
    }
    const client = inspectClientInfo(req, getConfig().inspect.token)
    if (!client.bot) {
      const receivedAt = Date.now()
      const path = normalizeInspectPath(payload.path)
      const accepted = []
      for (const raw of payload.events.slice(0, MAX_REPLAY_EVENTS)) {
        if (!raw || typeof raw !== "object" || typeof raw.type !== "number") continue
        let size = 0
        try {
          size = JSON.stringify(raw).length
        } catch {
          continue
        }
        if (size > MAX_REPLAY_EVENT_BYTES) continue
        const seq = (replaySeqBySession.get(sid) ?? 0) + 1
        replaySeqBySession.set(sid, seq)
        accepted.push({
          type: "replay",
          t: receivedAt,
          sid,
          seq,
          path,
          device: client.device,
          browser: client.browser,
          visitor: client.visitor,
          event: raw,
        })
      }
      if (accepted.length > 0) {
        enqueueReplay(accepted)
        sendLiveReplay({
          type: "replay",
          sid,
          path,
          device: client.device,
          browser: client.browser,
          visitor: client.visitor,
          events: accepted.map((entry) => entry.event),
        })
      }
    }
    res.statusCode = 204
    res.setHeader("Cache-Control", "no-store")
    res.end()
  }

  function drainInto(events, maxTaken = 60, maxBytes = 800_000) {
    let bytes = 0
    let taken = 0
    while (taken < maxTaken && replayQueue.length > 0) {
      const entry = replayQueue[0]
      if (taken > 0 && bytes + entry.size > maxBytes) break
      replayQueue.shift()
      replayQueueBytes = Math.max(0, replayQueueBytes - entry.size)
      bytes += entry.size
      events.push(entry.event)
      taken += 1
    }
    return taken
  }

  function shutdownLive() {
    liveClosed = true
    if (liveReconnectTimer) clearTimeout(liveReconnectTimer)
    if (liveSocket) {
      try {
        liveSocket.close()
      } catch {
        // already closed
      }
    }
  }

  return {
    handleInspectReplayCollect,
    flushReplay,
    connectInspectLive,
    shutdownLive,
    drainInto,
    remaining: () => replayQueue.length,
  }
}

