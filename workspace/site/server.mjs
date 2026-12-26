#!/usr/bin/env node
/**
 * N8code site runtime.
 *
 * One process per live website. It either serves a static deployment from
 * /srv/n8code-site/current or proxies to the site application on a loopback
 * port. The public edge router never talks to the application directly, so the
 * site container has exactly one exposed port (8080).
 *
 * Config: /etc/n8code/site.json
 *   {
 *     "siteId": "site_...",
 *     "kind": "static" | "service",
 *     "root": "/srv/n8code-site/current",
 *     "spa": true,
 *     "index": "index.html",
 *     "notFound": "404.html",
 *     "servicePort": 3000,
 *     "headers": { "X-Frame-Options": "SAMEORIGIN" }
 *   }
 */
import crypto from "node:crypto"
import http from "node:http"
import fs from "node:fs"
import fsp from "node:fs/promises"
import net from "node:net"
import path from "node:path"
import { pipeline } from "node:stream"
import zlib from "node:zlib"

const CONFIG_PATH = process.env.N8CODE_SITE_CONFIG || "/etc/n8code/site.json"
const BIND_HOST = process.env.N8CODE_SITE_HOST || "0.0.0.0"
const PORT = Number(process.env.N8CODE_SITE_PORT || 8080)
const HEALTH_PATH = "/__n8code/health"
const INSPECT_SCRIPT_PATH = process.env.N8CODE_INSPECT_SCRIPT || "/opt/n8code/site/inspect.js"
const INSPECT_REPLAY_SCRIPT_PATH =
  process.env.N8CODE_INSPECT_REPLAY_SCRIPT || "/opt/n8code/site/inspect-replay.js"
const INSPECT_SCRIPT_URL = "/__n8code/i.js"
const INSPECT_REPLAY_SCRIPT_URL = "/__n8code/r.js"
const INSPECT_COLLECT_PATH = "/__n8code/i/c"
const INSPECT_REPLAY_PATH = "/__n8code/i/r"
const INSPECT_DRAIN_PATH = "/__n8code/internal/drain"
const INSPECT_INGEST_PATH = "/api/sites/inspect/ingest"
const INSPECT_WS_PATH = "/api/sites/inspect/stream"
const MAX_INSPECT_BODY = 64 * 1024
const MAX_INSPECT_EVENTS = 100
const MAX_INJECT_BYTES = 1024 * 1024
const MAX_REPLAY_BODY = 512 * 1024
const MAX_REPLAY_EVENTS = 200
const MAX_REPLAY_EVENT_BYTES = 520_000
const REPLAY_QUEUE_MAX_BYTES = 2 * 1024 * 1024
const INSPECT_FLUSH_MS = 10_000
const INSPECT_QUEUE_MAX = 4000
const VITAL_METRICS = new Set(["LCP", "INP", "CLS", "TTFB", "FCP"])
const ERROR_KINDS = new Set(["js", "promise", "resource"])
const MAX_CONFIG_BYTES = 1024 * 1024
const MAX_RANGE_BYTES = 16 * 1024 * 1024
const PROXY_TIMEOUT_MS = 30_000
// Override only for local smoke tests; production always uses /srv/n8code-site.
const SITE_ROOT_PREFIX = process.env.N8CODE_SITE_ROOT_PREFIX || "/srv/n8code-site"
const HOP_BY_HOP = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
])

const MIME = new Map([
  [".html", "text/html; charset=utf-8"],
  [".htm", "text/html; charset=utf-8"],
  [".css", "text/css; charset=utf-8"],
  [".js", "text/javascript; charset=utf-8"],
  [".mjs", "text/javascript; charset=utf-8"],
  [".json", "application/json; charset=utf-8"],
  [".map", "application/json; charset=utf-8"],
  [".txt", "text/plain; charset=utf-8"],
  [".xml", "application/xml; charset=utf-8"],
  [".svg", "image/svg+xml"],
  [".png", "image/png"],
  [".jpg", "image/jpeg"],
  [".jpeg", "image/jpeg"],
  [".webp", "image/webp"],
  [".avif", "image/avif"],
  [".gif", "image/gif"],
  [".ico", "image/x-icon"],
  [".woff", "font/woff"],
  [".woff2", "font/woff2"],
  [".ttf", "font/ttf"],
  [".otf", "font/otf"],
  [".pdf", "application/pdf"],
  [".wasm", "application/wasm"],
  [".mp4", "video/mp4"],
  [".webm", "video/webm"],
  [".mp3", "audio/mpeg"],
  [".zip", "application/zip"],
])

let config
let startedAt = Date.now()
let inspectScript = null
let inspectReplayScript = null
const inspectQueue = []
let inspectTimer = null
let inspectFlushing = false
let inspectRetryAt = 0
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

function log(...args) {
  console.log(new Date().toISOString(), ...args)
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}

function loadConfig() {
  let raw
  try {
    const stat = fs.statSync(CONFIG_PATH)
    if (!stat.isFile() || stat.size > MAX_CONFIG_BYTES) {
      throw new Error(`${CONFIG_PATH} is not a small regular file`)
    }
    raw = fs.readFileSync(CONFIG_PATH, "utf8")
  } catch (error) {
    throw new Error(`cannot read ${CONFIG_PATH}: ${error.message}`)
  }
  let parsed
  try {
    parsed = JSON.parse(raw)
  } catch (error) {
    throw new Error(`${CONFIG_PATH} is not valid JSON: ${error.message}`)
  }
  const kind = parsed.kind === "service" ? "service" : "static"
  const siteId = typeof parsed.siteId === "string" ? parsed.siteId : ""
  if (!siteId) throw new Error("siteId is required")
  const inspect = sanitizeInspect(parsed.inspect, siteId)
  if (inspect) {
    try {
      const source = fs.readFileSync(INSPECT_SCRIPT_PATH, "utf8")
      if (source.length > 0) inspectScript = source
      else log(`inspect script ${INSPECT_SCRIPT_PATH} is empty; inspect disabled`)
    } catch (error) {
      log(`inspect enabled but ${INSPECT_SCRIPT_PATH} could not be read: ${error.message}`)
    }
    if (inspect.replay) {
      try {
        const source = fs.readFileSync(INSPECT_REPLAY_SCRIPT_PATH, "utf8")
        if (source.length > 0) inspectReplayScript = source
        else log(`replay script ${INSPECT_REPLAY_SCRIPT_PATH} is empty; replay disabled`)
      } catch (error) {
        log(`replay enabled but ${INSPECT_REPLAY_SCRIPT_PATH} could not be read: ${error.message}`)
      }
    }
  }
  if (kind === "static") {
    const root = path.resolve(String(parsed.root || `${SITE_ROOT_PREFIX}/current`))
    if (!insideRoot(SITE_ROOT_PREFIX, root)) {
      throw new Error(`root must be inside ${SITE_ROOT_PREFIX}`)
    }
    const index = typeof parsed.index === "string" && parsed.index ? parsed.index : "index.html"
    const notFound = typeof parsed.notFound === "string" ? parsed.notFound : ""
    const spa = parsed.spa !== false
    if (index.includes("/") || index.includes("\\") || index.startsWith(".")) {
      throw new Error("index must be a plain file name")
    }
    if (notFound && (notFound.includes("/") || notFound.includes("\\") || notFound.startsWith("."))) {
      throw new Error("notFound must be a plain file name")
    }
    config = {
      kind,
      siteId,
      root,
      index,
      notFound,
      spa,
      cachePreset: parsed.cachePreset === "aggressive" ? "aggressive" : "standard",
      headers: sanitizeHeaders(parsed.headers),
      redirects: sanitizeRedirects(parsed.redirects),
      previews: sanitizePreviews(parsed.previews),
      ...(inspect ? { inspect } : {}),
    }
  } else {
    const servicePort = Number(parsed.servicePort)
    if (!Number.isInteger(servicePort) || servicePort < 1024 || servicePort > 65535) {
      throw new Error("servicePort must be an integer between 1024 and 65535")
    }
    config = {
      kind,
      siteId,
      servicePort,
      headers: sanitizeHeaders(parsed.headers),
      redirects: sanitizeRedirects(parsed.redirects),
      ...(inspect ? { inspect } : {}),
    }
  }
  log(`loaded ${kind} site ${siteId}`)
}

function sanitizeInspect(value, siteId) {
  if (!value || typeof value !== "object" || value.enabled !== true) return undefined
  const token = typeof value.token === "string" ? value.token.trim() : ""
  const endpoint =
    typeof value.endpoint === "string" && /^https?:\/\//i.test(value.endpoint)
      ? value.endpoint.replace(/\/+$/, "")
      : ""
  if (!token || !endpoint) return undefined
  return {
    enabled: true,
    siteId,
    token,
    endpoint,
    consentRequired: value.consentRequired === true,
    replay: value.replay === true,
  }
}

function sanitizeRedirects(value) {
  if (!Array.isArray(value)) return []
  const output = []
  for (const entry of value) {
    if (!entry || typeof entry !== "object") continue
    const from = String(entry.from || "").trim()
    const to = String(entry.to || "").trim()
    const status = Number(entry.status)
    if (!from.startsWith("/") || from.startsWith("//")) continue
    if (!(to.startsWith("/") || /^https?:\/\//i.test(to))) continue
    if (![301, 302, 303, 307, 308].includes(status)) continue
    const cleanFrom = from.length > 1 ? from.replace(/\/+$/, "") : from
    output.push({ from: cleanFrom, to, status })
  }
  return output.slice(0, 200)
}

function sanitizePreviews(value) {
  if (!value || typeof value !== "object") return undefined
  const output = {}
  for (const [rawHost, rawDir] of Object.entries(value)) {
    const host = String(rawHost).trim().toLowerCase().replace(/\.$/, "")
    if (!/^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$/.test(host) || !rawDir) continue
    const dir = path.resolve(String(rawDir))
    if (!insideRoot(SITE_ROOT_PREFIX, dir)) continue
    output[host] = dir
  }
  return Object.keys(output).length > 0 ? output : undefined
}

function matchRedirect(req, redirects) {
  const pathname = safeUrlPath(req.url || "/")
  if (pathname === null) return null
  const rawUrl = String(req.url || "/")
  const queryIndex = rawUrl.indexOf("?")
  const query = queryIndex >= 0 ? rawUrl.slice(queryIndex) : ""
  for (const redirect of redirects) {
    let target = null
    if (redirect.from.endsWith("/*")) {
      const prefix = redirect.from.slice(0, -1)
      if (pathname.startsWith(prefix)) {
        const rest = pathname.slice(prefix.length)
        target = redirect.to.includes("*") ? redirect.to.replaceAll("*", rest) : redirect.to + rest
      }
    } else if (pathname === redirect.from) {
      target = redirect.to
    }
    if (target === null) continue
    if (query && target.startsWith("/") && !target.includes("?")) target += query
    return { status: redirect.status, location: target }
  }
  return null
}

function hostHeader(req) {
  return String(req.headers.host || "")
    .toLowerCase()
    .replace(/:\d+$/, "")
    .replace(/\.$/, "")
}

function sanitizeHeaders(value) {
  const output = {}
  if (!value || typeof value !== "object") return output
  for (const [key, raw] of Object.entries(value)) {
    if (!/^[A-Za-z0-9-]{1,64}$/.test(key)) continue
    if (typeof raw !== "string" || raw.length > 1024 || /[\r\n]/.test(raw)) continue
    output[key] = raw
  }
  return output
}

function applyHeaders(res) {
  res.setHeader("X-Content-Type-Options", "nosniff")
  res.setHeader("Referrer-Policy", "strict-origin-when-cross-origin")
  for (const [key, value] of Object.entries(config.headers || {})) res.setHeader(key, value)
}

function errorPage(title, detail) {
  return `<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title)}</title>
<style>
:root{color-scheme:light dark}body{font:15px/1.6 system-ui,-apple-system,Segoe UI,sans-serif;max-width:34rem;margin:12vh auto;padding:0 1.5rem;color:#1b2a44;background:#f7f9fc}
@media (prefers-color-scheme:dark){body{color:#e8edf5;background:#0f1726}code{background:#1b2a44}}
h1{font-size:1.35rem;margin:0 0 .5rem}code{background:#e8eef7;padding:.15rem .35rem;border-radius:.25rem}
</style>
<h1>${escapeHtml(title)}</h1>
<p>${escapeHtml(detail)}</p>`
}

function sendError(res, status, title, detail) {
  const body = errorPage(title, detail)
  res.statusCode = status
  res.setHeader("Content-Type", "text/html; charset=utf-8")
  res.setHeader("Cache-Control", "no-store")
  applyHeaders(res)
  res.end(body)
}

function safeUrlPath(rawUrl) {
  if (String(rawUrl || "").startsWith("//")) return null
  let pathname
  try {
    pathname = new URL(rawUrl, "http://site.invalid").pathname
  } catch {
    return null
  }
  try {
    pathname = decodeURIComponent(pathname)
  } catch {
    return null
  }
  if (pathname.includes("\0") || pathname.includes("\\")) return null
  // `//host/path` is a scheme-relative URL in a Location header.
  if (pathname.startsWith("//")) return null
  return pathname
}

function safeRedirectLocation(pathname, rawUrl) {
  const encoded = pathname
    .split("/")
    .map((segment) => encodeURIComponent(segment))
    .join("/")
  if (encoded.startsWith("//")) return "/"
  const queryIndex = String(rawUrl || "").indexOf("?")
  const query = queryIndex >= 0 ? String(rawUrl).slice(queryIndex) : ""
  return `${encoded}/${query}`
}

function insideRoot(root, candidate) {
  const relative = path.relative(root, candidate)
  return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative))
}

async function realInsideRoot(root, candidate) {
  try {
    const realRoot = await fsp.realpath(root)
    const realCandidate = await fsp.realpath(candidate)
    return insideRoot(realRoot, realCandidate)
  } catch {
    return false
  }
}

function etag(stat) {
  return `W/"${stat.size.toString(16)}-${Math.floor(stat.mtimeMs).toString(16)}"`
}

function cacheControl(pathname, index, preset) {
  const lower = pathname.toLowerCase()
  if (
    lower.endsWith(`/${index.toLowerCase()}`) ||
    lower === "/" ||
    lower.endsWith(".html") ||
    lower.endsWith(".htm") ||
    !pathname.includes(".")
  ) {
    // Aggressive lets a CDN keep whole pages for a few minutes; the control
    // plane purges the cache after every deploy. Standard always revalidates.
    return preset === "aggressive"
      ? "public, max-age=60, s-maxage=600, stale-while-revalidate=60"
      : "no-cache"
  }
  if (pathname.includes("/assets/") || /\.[0-9a-f]{8,}\./i.test(pathname)) {
    return "public, max-age=31536000, immutable"
  }
  return "public, max-age=3600"
}

function parseRange(header, size) {
  if (!header?.startsWith("bytes=")) return null
  const value = header.slice("bytes=".length).split(",")[0].trim()
  const match = /^(\d*)-(\d*)$/.exec(value)
  if (!match) return null
  let start = match[1] === "" ? null : Number(match[1])
  let end = match[2] === "" ? null : Number(match[2])
  if (start === null && end === null) return null
  if (start === null) {
    start = Math.max(0, size - end)
    end = size - 1
  } else if (end === null || end >= size) {
    end = size - 1
  }
  if (!Number.isFinite(start) || !Number.isFinite(end) || start < 0 || start > end || start >= size) {
    return null
  }
  if (end - start + 1 > MAX_RANGE_BYTES) return null
  return { start, end }
}

function inspectActive() {
  return Boolean(config.inspect && inspectScript)
}

function injectInspect(html) {
  if (!inspectActive()) return html
  if (html.includes("data-n8code-i")) return html
  const consent = config.inspect.consentRequired ? ' data-consent="1"' : ""
  const replay = config.inspect.replay ? ' data-replay="1"' : ""
  const tag = `<script src="${INSPECT_SCRIPT_URL}" defer data-n8code-i="1"${consent}${replay}></script>`
  const lower = html.toLowerCase()
  const bodyIndex = lower.lastIndexOf("</body>")
  if (bodyIndex >= 0) return html.slice(0, bodyIndex) + tag + html.slice(bodyIndex)
  const htmlIndex = lower.lastIndexOf("</html>")
  if (htmlIndex >= 0) return html.slice(0, htmlIndex) + tag + html.slice(htmlIndex)
  return html + tag
}

function sendInspectNotFound(res) {
  res.statusCode = 404
  res.setHeader("Content-Type", "text/plain; charset=utf-8")
  res.setHeader("Cache-Control", "no-store")
  res.end("Not found")
}

function handleInspectScript(res) {
  if (!inspectActive()) return sendInspectNotFound(res)
  res.statusCode = 200
  res.setHeader("Content-Type", "text/javascript; charset=utf-8")
  res.setHeader("Cache-Control", "public, max-age=300")
  res.setHeader("Content-Length", Buffer.byteLength(inspectScript))
  res.end(inspectScript)
}

function replayActive() {
  return Boolean(inspectActive() && config.inspect.replay && inspectReplayScript)
}

function handleInspectReplayScript(res) {
  if (!replayActive()) return sendInspectNotFound(res)
  res.statusCode = 200
  res.setHeader("Content-Type", "text/javascript; charset=utf-8")
  res.setHeader("Cache-Control", "public, max-age=300")
  res.setHeader("Content-Length", Buffer.byteLength(inspectReplayScript))
  res.end(inspectReplayScript)
}

function classifyUserAgent(raw) {
  const ua = String(raw || "")
  const bot =
    /bot\b|crawler|spider|slurp|bingpreview|facebookexternalhit|headlesschrome|lighthouse|pagespeed/i.test(
      ua,
    )
  let device = "desktop"
  if (/ipad|tablet/i.test(ua)) device = "tablet"
  else if (/mobi|android|iphone|ipod|windows phone/i.test(ua)) device = "mobile"
  let browser = "Other"
  if (/edg\//i.test(ua)) browser = "Edge"
  else if (/opr\/|opera/i.test(ua)) browser = "Opera"
  else if (/firefox\/|fxios/i.test(ua)) browser = "Firefox"
  else if (/chrome\/|crios/i.test(ua)) browser = "Chrome"
  else if (/safari\//i.test(ua)) browser = "Safari"
  return { device, browser, bot }
}

function readLimitedBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = []
    let size = 0
    let done = false
    req.on("data", (chunk) => {
      if (done) return
      size += chunk.length
      if (size > limit) {
        done = true
        reject(Object.assign(new Error("body too large"), { code: "TOO_LARGE" }))
        return
      }
      chunks.push(chunk)
    })
    req.on("end", () => {
      if (!done) resolve(Buffer.concat(chunks))
    })
    req.on("error", (error) => {
      if (!done) reject(error)
    })
  })
}

function replaceControlChars(value, replacement) {
  let cleaned = ""
  for (const char of value) {
    const code = char.charCodeAt(0)
    cleaned += code <= 0x1f || code === 0x7f ? replacement : char
  }
  return cleaned
}

function normalizeInspectPath(value) {
  let raw = String(value || "/")
  const cut = raw.search(/[?#]/)
  if (cut >= 0) raw = raw.slice(0, cut)
  if (!raw.startsWith("/")) raw = `/${raw}`
  raw = replaceControlChars(raw, "")
  return raw.slice(0, 255) || "/"
}

function inspectReferrer(raw, siteHost) {
  const value = String(raw || "").trim()
  if (!value) return "Direct"
  try {
    const url = new URL(value)
    if (url.protocol !== "http:" && url.protocol !== "https:") return "Direct"
    const host = url.hostname.toLowerCase().replace(/\.$/, "")
    if (!host) return "Direct"
    if (siteHost && (host === siteHost || host.endsWith(`.${siteHost}`))) return "Direct"
    return host.slice(0, 255)
  } catch {
    return "Direct"
  }
}

function normalizeInspectText(value, max) {
  return replaceControlChars(String(value || ""), " ").slice(0, max)
}

function inspectClientInfo(req) {
  const ua = req.headers["user-agent"] || ""
  const parsed = classifyUserAgent(ua)
  const forwarded = String(req.headers["x-forwarded-for"] || "")
  const ip = (forwarded.split(",")[0] || req.socket.remoteAddress || "").trim()
  const day = new Date().toISOString().slice(0, 10)
  const visitor = crypto
    .createHash("sha256")
    .update(`${config.inspect.token}|${day}|${ip}|${ua}`)
    .digest("hex")
    .slice(0, 32)
  return { ...parsed, visitor }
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
  const client = inspectClientInfo(req)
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
  if (token !== config.inspect.token) {
    res.statusCode = 403
    res.setHeader("Content-Type", "text/plain; charset=utf-8")
    res.end("Forbidden")
    return
  }
  const events = []
  for (const event of inspectQueue.splice(0, 100)) events.push(event)
  let bytes = 0
  let taken = 0
  while (taken < 60 && replayQueue.length > 0) {
    const entry = replayQueue[0]
    if (taken > 0 && bytes + entry.size > 800_000) break
    replayQueue.shift()
    replayQueueBytes = Math.max(0, replayQueueBytes - entry.size)
    bytes += entry.size
    events.push(entry.event)
    taken += 1
  }
  const remaining = inspectQueue.length + replayQueue.length
  const body = JSON.stringify({ siteId: config.siteId, events, remaining })
  res.statusCode = 200
  res.setHeader("Content-Type", "application/json; charset=utf-8")
  res.setHeader("Cache-Control", "no-store")
  res.setHeader("Content-Length", Buffer.byteLength(body))
  res.end(body)
}

function sanitizeSessionId(value) {
  const sid = String(value || "").trim()
  return /^[A-Za-z0-9_-]{6,64}$/.test(sid) ? sid : ""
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
  const client = inspectClientInfo(req)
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

function scheduleReplayFlush(delay) {
  if (replayTimer || !config.inspect) return
  replayTimer = setTimeout(() => {
    replayTimer = null
    void flushReplay()
  }, delay)
  if (typeof replayTimer.unref === "function") replayTimer.unref()
}

async function flushReplay() {
  if (replayFlushing || !config.inspect || replayQueue.length === 0) return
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
    const response = await fetch(`${config.inspect.endpoint}${INSPECT_INGEST_PATH}`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-n8code-site-token": config.inspect.token,
      },
      body: JSON.stringify({ siteId: config.siteId, events: batch.map((entry) => entry.event) }),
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

function inspectLiveSocketUrl() {
  try {
    const url = new URL(config.inspect.endpoint)
    url.protocol = url.protocol === "https:" ? "wss:" : "ws:"
    url.pathname = INSPECT_WS_PATH
    url.search = `?token=${encodeURIComponent(config.inspect.token)}`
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

function enqueueInspect(events) {
  for (const event of events) inspectQueue.push(event)
  if (inspectQueue.length > INSPECT_QUEUE_MAX) {
    inspectQueue.splice(0, inspectQueue.length - INSPECT_QUEUE_MAX)
  }
  scheduleInspectFlush(INSPECT_FLUSH_MS)
}

function scheduleInspectFlush(delay) {
  if (inspectTimer || !inspectActive()) return
  inspectTimer = setTimeout(() => {
    inspectTimer = null
    void flushInspect()
  }, delay)
  if (typeof inspectTimer.unref === "function") inspectTimer.unref()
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
    const response = await fetch(`${config.inspect.endpoint}${INSPECT_INGEST_PATH}`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-n8code-site-token": config.inspect.token,
      },
      body: JSON.stringify({ siteId: config.siteId, events: batch }),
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

function decodeHtmlBody(buffer, encoding) {
  const value = String(encoding || "").trim().toLowerCase()
  if (!value || value === "identity") return buffer
  if (value === "gzip" || value === "x-gzip") return zlib.gunzipSync(buffer)
  if (value === "deflate") return zlib.inflateSync(buffer)
  if (value === "br") return zlib.brotliDecompressSync(buffer)
  throw new Error(`unsupported content-encoding ${value}`)
}

async function serveFile(req, res, filePath, pathname, root = config.root, status = 200) {
  // Resolve the real path first and serve that exact path, so a symlink cannot
  // be swapped between the containment check and the read.
  let realFile
  try {
    realFile = await fsp.realpath(filePath)
  } catch {
    return false
  }
  if (!(await realInsideRoot(root, realFile))) {
    sendError(res, 403, "Forbidden", "That path is not part of this site.")
    return true
  }
  let stat
  try {
    stat = await fsp.stat(realFile)
  } catch {
    return false
  }
  if (!stat.isFile()) return false
  const type = MIME.get(path.extname(filePath).toLowerCase()) || "application/octet-stream"
  const range = parseRange(req.headers.range, stat.size)
  const canInject =
    inspectActive() &&
    type.startsWith("text/html") &&
    !range &&
    stat.size <= MAX_INJECT_BYTES &&
    (status === 200 || status === 404)
  const tag = canInject ? `${etag(stat)}-i` : etag(stat)
  res.setHeader("Content-Type", type)
  res.setHeader("Cache-Control", cacheControl(pathname, config.index, config.cachePreset))
  res.setHeader("ETag", tag)
  res.setHeader("Last-Modified", stat.mtime.toUTCString())
  applyHeaders(res)
  if (req.headers["if-none-match"] === tag) {
    res.statusCode = 304
    res.removeHeader("Content-Length")
    res.end()
    return true
  }
  if (range) {
    res.statusCode = 206
    res.setHeader("Content-Range", `bytes ${range.start}-${range.end}/${stat.size}`)
    res.setHeader("Accept-Ranges", "bytes")
    res.setHeader("Content-Length", range.end - range.start + 1)
    if (req.method === "HEAD") {
      res.end()
      return true
    }
    pipeline(fs.createReadStream(realFile, range), res, () => undefined)
    return true
  }
  res.statusCode = status
  res.setHeader("Accept-Ranges", "bytes")
  if (canInject) {
    let injected
    try {
      const html = await fsp.readFile(realFile, "utf8")
      injected = Buffer.from(injectInspect(html), "utf8")
    } catch {
      injected = null
    }
    if (injected) {
      res.setHeader("Content-Length", injected.length)
      if (req.method === "HEAD") {
        res.end()
        return true
      }
      res.end(injected)
      return true
    }
  }
  res.setHeader("Content-Length", stat.size)
  if (req.method === "HEAD") {
    res.end()
    return true
  }
  pipeline(fs.createReadStream(realFile), res, () => undefined)
  return true
}

async function handleStatic(req, res) {
  if (req.method !== "GET" && req.method !== "HEAD") {
    res.setHeader("Allow", "GET, HEAD")
    return sendError(res, 405, "Method not allowed", "This site only accepts GET and HEAD requests.")
  }
  const pathname = safeUrlPath(req.url || "/")
  if (pathname === null) return sendError(res, 400, "Bad request", "The requested path is not valid.")
  const host = hostHeader(req)
  const root =
    (config.previews && Object.hasOwn(config.previews, host)
      ? config.previews[host]
      : undefined) || config.root
  let candidate = path.resolve(root, `.${pathname}`)
  if (!insideRoot(root, candidate)) {
    return sendError(res, 403, "Forbidden", "That path is not part of this site.")
  }
  const segments = pathname.split("/")
  if (
    segments.some(
      (segment) => segment.startsWith(".") && segment !== "" && segment !== ".well-known",
    )
  ) {
    return sendError(res, 404, "Not found", "That file does not exist.")
  }
  try {
    const stat = await fsp.stat(candidate)
    if (stat.isDirectory()) {
      if (!pathname.endsWith("/")) {
        res.statusCode = 308
        res.setHeader("Location", safeRedirectLocation(pathname, req.url))
        return res.end()
      }
      candidate = path.join(candidate, config.index)
    }
    if (await serveFile(req, res, candidate, pathname, root)) return
  } catch {
    // fall through to SPA/404 handling
  }
  const acceptsHtml = String(req.headers.accept || "").includes("text/html")
  if (config.spa && acceptsHtml) {
    const index = path.join(root, config.index)
    if (await serveFile(req, res, index, pathname, root, 200)) return
  }
  if (config.notFound) {
    const notFound = path.join(root, config.notFound)
    if (await serveFile(req, res, notFound, pathname, root, 404)) return
  }
  sendError(res, 404, "Page not found", "That page does not exist on this site.")
}

function proxyHeaders(req) {
  const headers = { ...req.headers }
  for (const key of HOP_BY_HOP) delete headers[key]
  const remote = req.socket.remoteAddress || ""
  // The edge router is the trusted proxy hop. Never append a value the client
  // supplied in X-Forwarded-* to the upstream request.
  delete headers["x-forwarded-for"]
  delete headers["x-forwarded-host"]
  headers["x-forwarded-for"] = remote
  headers["x-forwarded-proto"] = req.headers["x-forwarded-proto"] || "http"
  headers["x-forwarded-host"] = req.headers.host || ""
  headers["x-real-ip"] = remote
  return headers
}

function handleServiceResponse(req, res, response) {
  const status = response.statusCode || 502
  const contentType = String(response.headers["content-type"] || "").toLowerCase()
  const canInspect =
    inspectActive() &&
    req.method === "GET" &&
    status !== 204 &&
    status !== 304 &&
    contentType.includes("text/html")
  if (!canInspect) {
    res.writeHead(status, response.headers)
    pipeline(response, res, () => undefined)
    return
  }
  const chunks = []
  let size = 0
  let overflow = false
  const sendRaw = () => {
    if (res.headersSent) return
    res.writeHead(status, response.headers)
    for (const chunk of chunks) res.write(chunk)
    chunks.length = 0
    response.pipe(res)
  }
  response.on("data", (chunk) => {
    if (overflow) return
    size += chunk.length
    if (size > MAX_INJECT_BYTES) {
      overflow = true
      response.pause()
      sendRaw()
      return
    }
    chunks.push(chunk)
  })
  response.on("end", () => {
    if (overflow || res.headersSent) return
    const raw = Buffer.concat(chunks)
    try {
      const decoded = decodeHtmlBody(raw, response.headers["content-encoding"])
      const body = Buffer.from(injectInspect(decoded.toString("utf8")), "utf8")
      const headers = { ...response.headers }
      delete headers["content-encoding"]
      delete headers["transfer-encoding"]
      delete headers["content-length"]
      if (headers.etag) headers.etag = String(headers.etag).replace(/"$/, '-i"')
      headers["content-length"] = String(body.length)
      res.writeHead(status, headers)
      res.end(body)
    } catch (error) {
      log(`inspect injection skipped: ${error.message}`)
      res.writeHead(status, response.headers)
      res.end(raw)
    }
  })
  response.on("error", () => {
    if (!res.headersSent) res.destroy()
    else res.destroy()
  })
}

function handleService(req, res) {
  const headers = proxyHeaders(req)
  const upstream = http.request(
    {
      host: "127.0.0.1",
      port: config.servicePort,
      method: req.method,
      path: req.url,
      headers,
      timeout: PROXY_TIMEOUT_MS,
    },
    (response) => {
      handleServiceResponse(req, res, response)
    },
  )
  upstream.on("timeout", () => upstream.destroy(new Error("upstream timeout")))
  upstream.on("error", (error) => {
    log(`upstream error: ${error.message}`)
    if (!res.headersSent) {
      sendError(res, 502, "Site unavailable", "The application did not answer. Try again in a moment.")
    } else {
      res.destroy()
    }
  })
  pipeline(req, upstream, () => undefined)
}

function handleUpgrade(req, socket, head) {
  if (config.kind !== "service") {
    socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n")
    return socket.destroy()
  }
  const upstream = net.connect(config.servicePort, "127.0.0.1", () => {
    const headers = proxyHeaders(req)
    headers.connection = "Upgrade"
    headers.upgrade = req.headers.upgrade || "websocket"
    const lines = [`GET ${req.url} HTTP/1.1`]
    for (const [key, value] of Object.entries(headers)) {
      if (Array.isArray(value)) for (const item of value) lines.push(`${key}: ${item}`)
      else if (value !== undefined) lines.push(`${key}: ${value}`)
    }
    upstream.write(`${lines.join("\r\n")}\r\n\r\n`)
    if (head?.length) upstream.write(head)
    socket.pipe(upstream).pipe(socket)
  })
  upstream.on("error", () => socket.destroy())
  socket.on("error", () => upstream.destroy())
}

function probeServicePort(callback) {
  const socket = net.connect(config.servicePort, "127.0.0.1")
  let settled = false
  const finish = (ok, error) => {
    if (settled) return
    settled = true
    clearTimeout(timer)
    socket.destroy()
    callback(ok, error)
  }
  const timer = setTimeout(() => finish(false, "upstream timeout"), 1500)
  socket.once("connect", () => finish(true))
  socket.once("error", (error) => finish(false, error.message))
}

function respondHealth(res, statusCode, payload) {
  res.statusCode = statusCode
  res.setHeader("Content-Type", "application/json")
  res.setHeader("Cache-Control", "no-store")
  res.end(JSON.stringify(payload))
}

function handleHealth(res) {
  const base = { uptimeSeconds: Math.floor((Date.now() - startedAt) / 1000) }
  if (config.kind === "service") {
    probeServicePort((ok, error) => {
      if (ok) respondHealth(res, 200, { ok: true, ...base })
      else respondHealth(res, 503, { ok: false, ...base, error: error || "app not ready" })
    })
    return
  }
  const indexPath = path.join(config.root, config.index)
  let ready = false
  try {
    ready = fs.statSync(indexPath).isFile()
  } catch {
    ready = false
  }
  if (ready) respondHealth(res, 200, { ok: true, ...base })
  else respondHealth(res, 503, { ok: false, ...base, error: `${config.index} is not deployed yet` })
}

const server = http.createServer((req, res) => {
  if (req.url === HEALTH_PATH || req.url?.startsWith(`${HEALTH_PATH}?`)) {
    handleHealth(res)
    return
  }
  const requestPath = String(req.url || "").split("?")[0]
  if (requestPath === INSPECT_SCRIPT_URL && (req.method === "GET" || req.method === "HEAD")) {
    handleInspectScript(res)
    return
  }
  if (
    requestPath === INSPECT_REPLAY_SCRIPT_URL &&
    (req.method === "GET" || req.method === "HEAD")
  ) {
    handleInspectReplayScript(res)
    return
  }
  if (requestPath === INSPECT_COLLECT_PATH && req.method === "POST") {
    handleInspectCollect(req, res).catch((error) => {
      log(`inspect collect failed: ${error.message}`)
      if (!res.headersSent) {
        res.statusCode = 500
        res.end()
      }
    })
    return
  }
  if (requestPath === INSPECT_REPLAY_PATH && req.method === "POST") {
    handleInspectReplayCollect(req, res).catch((error) => {
      log(`inspect replay collect failed: ${error.message}`)
      if (!res.headersSent) {
        res.statusCode = 500
        res.end()
      }
    })
    return
  }
  if (requestPath === INSPECT_DRAIN_PATH && req.method === "POST") {
    handleInspectDrain(req, res)
    return
  }
  if (config.redirects && config.redirects.length > 0) {
    const redirect = matchRedirect(req, config.redirects)
    if (redirect) {
      res.statusCode = redirect.status
      res.setHeader("Location", redirect.location)
      res.setHeader("Cache-Control", "no-store")
      res.end()
      return
    }
  }
  if (config.kind === "service") return handleService(req, res)
  handleStatic(req, res).catch((error) => {
    log(`request failed: ${error.stack || error.message}`)
    if (!res.headersSent) sendError(res, 500, "Site error", "The site could not render this page.")
    else res.destroy()
  })
})
server.on("upgrade", handleUpgrade)
server.requestTimeout = 60_000
server.headersTimeout = 65_000
server.keepAliveTimeout = 65_000

function shutdown(signal) {
  log(`${signal}; shutting down`)
  liveClosed = true
  if (liveReconnectTimer) clearTimeout(liveReconnectTimer)
  if (liveSocket) {
    try {
      liveSocket.close()
    } catch {
      // already closed
    }
  }
  void flushInspect()
  void flushReplay()
  server.close(() => process.exit(0))
  setTimeout(() => process.exit(0), 5_000).unref()
}
process.on("SIGTERM", () => shutdown("SIGTERM"))
process.on("SIGINT", () => shutdown("SIGINT"))

try {
  loadConfig()
} catch (error) {
  console.error(`[n8code-site] ${error.message}`)
  process.exit(1)
}

server.listen(PORT, BIND_HOST, () => {
  startedAt = Date.now()
  log(`listening on ${BIND_HOST}:${PORT} (${config.kind})`)
  if (replayActive()) connectInspectLive()
})
