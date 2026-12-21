#!/usr/bin/env node
/**
 * N8code edge router.
 *
 * Runs in the per-host n8code-edge container. It owns no site data and never
 * builds anything: it maps a verified Host to a private site-container target
 * and proxies HTTP/WebSocket traffic there. The route table is pushed by the
 * control plane to /etc/n8code/routes.json and reloaded in place.
 *
 * Direct mode: Caddy terminates TLS and proxies to this router on :8080.
 * Shared mode: the host's existing front Caddy terminates TLS and proxies to
 * this router on :8080. In both modes the router only sees HTTP.
 */
import http from "node:http"
import fs from "node:fs"
import net from "node:net"

const ROUTES_PATH = process.env.N8CODE_EDGE_ROUTES || "/etc/n8code/routes.json"
const PORT = Number(process.env.N8CODE_EDGE_PORT || 8080)
const ASK_PORT = Number(process.env.N8CODE_EDGE_ASK_PORT || 8081)
const BIND_HOST = process.env.N8CODE_EDGE_HOST || "0.0.0.0"
// Direct mode: Caddy runs in this container and asks 127.0.0.1. Shared mode:
// the host's front Caddy asks the edge over the private Incus bridge, so the
// installer writes N8CODE_EDGE_ASK_HOST=0.0.0.0 into edge.env.
const ASK_HOST = process.env.N8CODE_EDGE_ASK_HOST || "127.0.0.1"
const HEALTH_PATH = "/__n8code/health"
const MAX_ROUTE_BYTES = 4 * 1024 * 1024
const PROXY_TIMEOUT_MS = 30_000
const ROUTE_POLL_MS = 2_000
const TARGET_PORT = 8080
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
const PRIVATE_TARGET = /^(10\.|127\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)/
// Production routes always point at a site container on the private bridge.
// Loopback is only for local smoke tests; allowing it in production would let
// a bad route point the edge at itself.
const ALLOW_LOOPBACK = process.env.N8CODE_EDGE_ALLOW_LOOPBACK === "1"

let routes = new Map()
let routeMtime = 0
let startedAt = Date.now()

function log(...args) {
  console.log(new Date().toISOString(), ...args)
}

function normalizeHost(raw) {
  if (typeof raw !== "string") return null
  const value = raw.trim().toLowerCase()
  if (!value) return null
  let hostname
  try {
    hostname = new URL(`http://${value}`).hostname.toLowerCase()
  } catch {
    return null
  }
  if (!hostname || hostname.includes(":") || hostname.startsWith(".") || hostname.endsWith(".")) {
    return null
  }
  if (!/^[a-z0-9.-]+$/.test(hostname)) return null
  return hostname
}

function validTarget(raw) {
  if (typeof raw !== "string") return null
  const match = /^([0-9a-fA-F:.]+):(\d{1,5})$/.exec(raw.trim())
  if (!match) return null
  if (!PRIVATE_TARGET.test(match[1])) return null
  // The whole 127.0.0.0/8 block is loopback, not only 127.0.0.1.
  if (!ALLOW_LOOPBACK && (/^127\./.test(match[1]) || match[1] === "::1")) return null
  if (Number(match[2]) !== TARGET_PORT) return null
  return `${match[1]}:${match[2]}`
}

function loadRoutes() {
  let stat
  try {
    stat = fs.statSync(ROUTES_PATH)
  } catch {
    routes = new Map()
    log(`routes file missing: ${ROUTES_PATH}`)
    return
  }
  if (!stat.isFile() || stat.size > MAX_ROUTE_BYTES) {
    log(`routes file invalid: ${ROUTES_PATH}`)
    return
  }
  if (stat.mtimeMs === routeMtime) return
  let parsed
  try {
    parsed = JSON.parse(fs.readFileSync(ROUTES_PATH, "utf8"))
  } catch (error) {
    log(`routes JSON invalid: ${error.message}`)
    return
  }
  const entries = parsed && typeof parsed === "object" ? parsed.routes : null
  if (!entries || typeof entries !== "object") {
    log("routes JSON has no routes object")
    return
  }
  const next = new Map()
  for (const [rawHost, entry] of Object.entries(entries)) {
    const host = normalizeHost(rawHost)
    if (!host || !entry || typeof entry !== "object") continue
    const target = validTarget(entry.target)
    if (!target) {
      log(`skipping invalid target for ${host}`)
      continue
    }
    next.set(host, {
      target,
      siteId: typeof entry.siteId === "string" ? entry.siteId : "",
      kind: entry.kind === "service" ? "service" : "static",
      ...(typeof entry.redirectTo === "string" &&
      normalizeHost(entry.redirectTo) &&
      normalizeHost(entry.redirectTo) !== host
        ? { redirectTo: normalizeHost(entry.redirectTo) }
        : {}),
    })
  }
  routes = next
  routeMtime = stat.mtimeMs
  log(`loaded ${routes.size} route(s)`)
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}

function errorPage(title, detail) {
  return `<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title)}</title>
<style>
:root{color-scheme:light dark}body{font:15px/1.6 system-ui,-apple-system,Segoe UI,sans-serif;max-width:34rem;margin:12vh auto;padding:0 1.5rem;color:#1b2a44;background:#f7f9fc}
@media (prefers-color-scheme:dark){body{color:#e8edf5;background:#0f1726}}
h1{font-size:1.35rem;margin:0 0 .5rem}
</style>
<h1>${escapeHtml(title)}</h1>
<p>${escapeHtml(detail)}</p>`
}

function sendError(res, status, title, detail) {
  res.statusCode = status
  res.setHeader("Content-Type", "text/html; charset=utf-8")
  res.setHeader("Cache-Control", "no-store")
  res.setHeader("X-Content-Type-Options", "nosniff")
  res.setHeader("Referrer-Policy", "strict-origin-when-cross-origin")
  res.end(errorPage(title, detail))
}

function requestHost(req) {
  return normalizeHost(req.headers.host)
}

function stripControlPlaneCookies(cookie) {
  if (!cookie) return undefined
  const kept = String(cookie)
    .split(";")
    .map((part) => part.trim())
    .filter((part) => part && !/^n8code_(session|region|csrf)=/i.test(part))
  return kept.length ? kept.join("; ") : undefined
}

function proxyHeaders(req) {
  const headers = { ...req.headers }
  for (const key of HOP_BY_HOP) delete headers[key]
  const remote = req.socket.remoteAddress || ""
  // Do not append attacker-supplied X-Forwarded-* values. The edge only trusts
  // the immediate proxy hop; the host comes from the Host header it verified.
  delete headers["x-forwarded-for"]
  delete headers["x-forwarded-host"]
  headers["x-forwarded-for"] = remote
  headers["x-forwarded-proto"] = req.headers["x-forwarded-proto"] || "http"
  headers["x-forwarded-host"] = req.headers.host || ""
  headers["x-real-ip"] = remote
  const cookie = stripControlPlaneCookies(headers.cookie)
  if (cookie) headers.cookie = cookie
  else delete headers.cookie
  return headers
}

function handleProxy(req, res) {
  const host = requestHost(req)
  const route = host ? routes.get(host) : null
  if (!route) {
    return sendError(res, 404, "Site not found", "This domain is not connected to an N8code site.")
  }
  if (route.redirectTo) {
    const rawUrl = String(req.url || "/")
    const target = rawUrl.startsWith("/") && !rawUrl.startsWith("//") ? rawUrl : "/"
    res.statusCode = 301
    res.setHeader("Location", `https://${route.redirectTo}${target}`)
    res.setHeader("Cache-Control", "no-store")
    res.end()
    return
  }
  const [targetHost, targetPort] = route.target.split(":")
  const upstream = http.request(
    {
      host: targetHost,
      port: Number(targetPort),
      method: req.method,
      path: req.url,
      headers: proxyHeaders(req),
      timeout: PROXY_TIMEOUT_MS,
    },
    (response) => {
      res.writeHead(response.statusCode || 502, response.headers)
      response.pipe(res)
    },
  )
  upstream.on("timeout", () => upstream.destroy(new Error("upstream timeout")))
  upstream.on("error", (error) => {
    log(`proxy failed for ${host}: ${error.message}`)
    if (!res.headersSent) {
      sendError(res, 503, "Site offline", "This site is temporarily unavailable. Try again in a moment.")
    } else {
      res.destroy()
    }
  })
  req.pipe(upstream)
}

function handleUpgrade(req, socket, head) {
  const host = requestHost(req)
  const route = host ? routes.get(host) : null
  if (!route) {
    socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n")
    return socket.destroy()
  }
  if (route.redirectTo) {
    socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n")
    return socket.destroy()
  }
  const [targetHost, targetPort] = route.target.split(":")
  const upstream = net.connect(Number(targetPort), targetHost, () => {
    const headers = proxyHeaders(req)
    // These are hop-by-hop for normal HTTP but required for the WebSocket
    // handshake. Re-add them only on the upgrade path.
    headers.connection = "Upgrade"
    headers.upgrade = req.headers.upgrade || "websocket"
    delete headers["proxy-connection"]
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

const server = http.createServer((req, res) => {
  if (req.url === HEALTH_PATH || req.url?.startsWith(`${HEALTH_PATH}?`)) {
    res.setHeader("Content-Type", "application/json")
    res.setHeader("Cache-Control", "no-store")
    res.end(
      JSON.stringify({
        ok: true,
        uptimeSeconds: Math.floor((Date.now() - startedAt) / 1000),
      }),
    )
    return
  }
  handleProxy(req, res)
})
server.on("upgrade", handleUpgrade)
server.requestTimeout = 60_000
server.headersTimeout = 65_000
server.keepAliveTimeout = 65_000

// Caddy's on-demand TLS asks this endpoint before issuing a certificate.
// It only approves domains already present in the verified route table.
const askServer = http.createServer((req, res) => {
  if (req.url === HEALTH_PATH || req.url?.startsWith(`${HEALTH_PATH}?`)) {
    res.setHeader("Content-Type", "application/json")
    res.end(JSON.stringify({ ok: true }))
    return
  }
  let domain = null
  try {
    const url = new URL(req.url || "/", "http://edge.invalid")
    domain = normalizeHost(url.searchParams.get("domain"))
  } catch {
    // Malformed query strings are simply not approved.
  }
  if (domain && routes.has(domain)) {
    res.statusCode = 200
    res.end("ok")
    return
  }
  res.statusCode = 404
  res.end("unknown domain")
})
askServer.requestTimeout = 10_000
askServer.headersTimeout = 12_000

function shutdown(signal) {
  log(`${signal}; shutting down`)
  server.close()
  askServer.close()
  setTimeout(() => process.exit(0), 5_000).unref()
}
process.on("SIGTERM", () => shutdown("SIGTERM"))
process.on("SIGINT", () => shutdown("SIGINT"))
process.on("SIGHUP", () => loadRoutes())

loadRoutes()
fs.watchFile(ROUTES_PATH, { interval: ROUTE_POLL_MS }, () => loadRoutes())
server.listen(PORT, BIND_HOST, () => {
  startedAt = Date.now()
  log(`router listening on ${BIND_HOST}:${PORT}`)
})
askServer.listen(ASK_PORT, ASK_HOST, () => log(`tls ask listening on ${ASK_HOST}:${ASK_PORT}`))
