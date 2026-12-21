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
import http from "node:http"
import fs from "node:fs"
import fsp from "node:fs/promises"
import net from "node:net"
import path from "node:path"
import { pipeline } from "node:stream"

const CONFIG_PATH = process.env.N8CODE_SITE_CONFIG || "/etc/n8code/site.json"
const BIND_HOST = process.env.N8CODE_SITE_HOST || "0.0.0.0"
const PORT = Number(process.env.N8CODE_SITE_PORT || 8080)
const HEALTH_PATH = "/__n8code/health"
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
    }
  }
  log(`loaded ${kind} site ${siteId}`)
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
  const tag = etag(stat)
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
  const range = parseRange(req.headers.range, stat.size)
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
      res.writeHead(response.statusCode || 502, response.headers)
      pipeline(response, res, () => undefined)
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
})
