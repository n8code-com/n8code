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
import { createEdgeProxy } from "./lib/proxy.mjs"
import { createRouteTable, ROUTE_POLL_MS, routesPath } from "./lib/routes.mjs"

const PORT = Number(process.env.N8CODE_EDGE_PORT || 8080)
const ASK_PORT = Number(process.env.N8CODE_EDGE_ASK_PORT || 8081)
const BIND_HOST = process.env.N8CODE_EDGE_HOST || "0.0.0.0"
// Direct mode: Caddy runs in this container and asks 127.0.0.1. Shared mode:
// the host's front Caddy asks the edge over the Docker network, so the
// installer writes N8CODE_EDGE_ASK_HOST=0.0.0.0 into edge.env.
const ASK_HOST = process.env.N8CODE_EDGE_ASK_HOST || "127.0.0.1"
const HEALTH_PATH = "/__n8code/health"

let startedAt = Date.now()

function log(...args) {
  console.log(new Date().toISOString(), ...args)
}

const routeTable = createRouteTable({ log })
const { handleProxy, handleUpgrade } = createEdgeProxy({ routeTable, log })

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
    domain = routeTable.normalizeHost(url.searchParams.get("domain"))
  } catch {
    // Malformed query strings are simply not approved.
  }
  if (domain && routeTable.has(domain)) {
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
process.on("SIGHUP", () => routeTable.loadRoutes())

routeTable.loadRoutes()
fs.watchFile(routesPath, { interval: ROUTE_POLL_MS }, () => routeTable.loadRoutes())
server.listen(PORT, BIND_HOST, () => {
  startedAt = Date.now()
  log(`router listening on ${BIND_HOST}:${PORT}`)
})
askServer.listen(ASK_PORT, ASK_HOST, () => log(`tls ask listening on ${ASK_HOST}:${ASK_PORT}`))
