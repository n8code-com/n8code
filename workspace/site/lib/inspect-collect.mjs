import { hostHeader } from "./util.mjs"
import {
  inspectClientInfo,
  inspectReferrer,
  normalizeInspectPath,
  normalizeInspectText,
  readLimitedBody,
} from "./inspect-util.mjs"

const MAX_INSPECT_BODY = 64 * 1024
const MAX_INSPECT_EVENTS = 100
const INSPECT_FLUSH_MS = 10_000
const INSPECT_QUEUE_MAX = 4000
const VITAL_METRICS = new Set(["LCP", "INP", "CLS", "TTFB", "FCP"])
const ERROR_KINDS = new Set(["js", "promise", "resource"])
const INSPECT_INGEST_PATH = "/api/sites/inspect/ingest"

/**
 * Pageview/error/vital collector plus the authenticated loopback drain used by
 * the control plane when the site container cannot reach the API directly.
 */
export function createInspectCollector({
  getConfig,
  inspectActive,
  sendInspectNotFound,
  log,
  replay,
}) {
  const inspectQueue = []
  let inspectTimer = null
  let inspectFlushing = false
  let inspectRetryAt = 0

  function scheduleInspectFlush(delay) {
    if (inspectTimer || !inspectActive()) return
    inspectTimer = setTimeout(() => {
      inspectTimer = null
      void flushInspect()
    }, delay)
    if (typeof inspectTimer.unref === "function") inspectTimer.unref()
  }

  function enqueueInspect(events) {
    for (const event of events) inspectQueue.push(event)
    if (inspectQueue.length > INSPECT_QUEUE_MAX) {
      inspectQueue.splice(0, inspectQueue.length - INSPECT_QUEUE_MAX)
    }
    scheduleInspectFlush(INSPECT_FLUSH_MS)
  }

  async function flushInspect() {
    if (inspectFlushing || !inspectActive() || inspectQueue.length === 0) return
    const now = Date.now()
    if (now < inspectRetryAt) {
      scheduleInspectFlush(Math.min(60_000, inspectRetryAt - now + 500))
      return
    }
    inspectFlushing = true
    const batch = inspectQueue.slice(0, 100)
    try {
      const response = await fetch(`${getConfig().inspect.endpoint}${INSPECT_INGEST_PATH}`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-n8code-site-token": getConfig().inspect.token,
        },
        body: JSON.stringify({ siteId: getConfig().siteId, events: batch }),
        signal: AbortSignal.timeout(10_000),
      })
      if (!response.ok) throw new Error(`ingest answered ${response.status}`)
      inspectQueue.splice(0, batch.length)
      inspectRetryAt = 0
    } catch (error) {
      inspectRetryAt = Date.now() + 30_000
      log(`inspect flush failed: ${error.message}`)
    } finally {
      inspectFlushing = false
    }
    if (inspectQueue.length > 0) {
      scheduleInspectFlush(inspectQueue.length >= 100 ? 500 : INSPECT_FLUSH_MS)
    }
  }

  async function handleInspectCollect(req, res) {
    if (!inspectActive()) return sendInspectNotFound(res)
    let body
    try {
      body = await readLimitedBody(req, MAX_INSPECT_BODY)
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
    if (!payload || !Array.isArray(payload.events)) {
      res.statusCode = 204
      res.setHeader("Cache-Control", "no-store")
      res.end()
      return
    }
    const siteHost = hostHeader(req)
    const client = inspectClientInfo(req, getConfig().inspect.token)
    if (!client.bot) {
      const session = normalizeInspectText(payload.sid, 64)
      const receivedAt = Date.now()
      const events = []
      for (const entry of payload.events.slice(0, MAX_INSPECT_EVENTS)) {
        if (!entry || typeof entry !== "object") continue
        if (entry.type === "pv") {
          events.push({
            type: "pageview",
            t: receivedAt,
            path: normalizeInspectPath(entry.path),
            title: normalizeInspectText(entry.title, 200),
            ref: inspectReferrer(entry.ref, siteHost),
            device: client.device,
            browser: client.browser,
            visitor: client.visitor,
            session,
          })
        } else if (entry.type === "err") {
          const message = normalizeInspectText(entry.message, 500)
          if (!message) continue
          events.push({
            type: "error",
            t: receivedAt,
            kind: ERROR_KINDS.has(entry.kind) ? entry.kind : "js",
            message,
            source: normalizeInspectText(entry.source, 500),
            line: Math.max(0, Math.floor(Number(entry.line) || 0)),
            col: Math.max(0, Math.floor(Number(entry.col) || 0)),
            stack: normalizeInspectText(entry.stack, 2000),
            path: normalizeInspectPath(entry.path),
            device: client.device,
            browser: client.browser,
            visitor: client.visitor,
          })
        } else if (entry.type === "vital") {
          const metric = String(entry.metric || "").toUpperCase()
          const value = Number(entry.value)
          if (!VITAL_METRICS.has(metric)) continue
          if (!Number.isFinite(value) || value < 0 || value > 600000) continue
          events.push({
            type: "vital",
            t: receivedAt,
            metric,
            value,
            path: normalizeInspectPath(entry.path),
            device: client.device,
            browser: client.browser,
            visitor: client.visitor,
          })
        }
      }
      if (events.length > 0) enqueueInspect(events)
    }
    res.statusCode = 204
    res.setHeader("Cache-Control", "no-store")
    res.end()
  }

  /**
   * Internal queue drain for the control plane: when the runtime cannot reach
   * the API (for example local dev where the API lives on the operator's
   * machine), the API pulls queued events over the host SSH channel by running
   * `docker exec … curl http://127.0.0.1:8080/__n8code/internal/drain`.
   * Only loopback callers holding the site token are accepted.
   */
  function handleInspectDrain(req, res) {
    if (!inspectActive()) return sendInspectNotFound(res)
    const remote = String(req.socket.remoteAddress || "")
    const local =
      remote === "127.0.0.1" ||
      remote === "::1" ||
      remote === "::ffff:127.0.0.1" ||
      remote === ""
    if (!local) {
      res.statusCode = 403
      res.setHeader("Content-Type", "text/plain; charset=utf-8")
      res.end("Forbidden")
      return
    }
    const token = String(req.headers["x-n8code-site-token"] || "")
    if (token !== getConfig().inspect.token) {
      res.statusCode = 403
      res.setHeader("Content-Type", "text/plain; charset=utf-8")
      res.end("Forbidden")
      return
    }
    const events = []
    for (const event of inspectQueue.splice(0, 100)) events.push(event)
    replay.drainInto(events, 60, 800_000)
    const remaining = inspectQueue.length + replay.remaining()
    const body = JSON.stringify({ siteId: getConfig().siteId, events, remaining })
    res.statusCode = 200
    res.setHeader("Content-Type", "application/json; charset=utf-8")
    res.setHeader("Cache-Control", "no-store")
    res.setHeader("Content-Length", Buffer.byteLength(body))
    res.end(body)
  }

  return { handleInspectCollect, handleInspectDrain, flushInspect }
}
