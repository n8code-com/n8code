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
 *
 * Implementation lives under ./lib/: config parsing, static serving, service
 * proxying, health checks, HTTP utilities and the inspect/replay collector are
 * separate modules so each can be reviewed and tested independently.
 */
import http from "node:http"
import {
  CONFIG_PATH,
  INSPECT_REPLAY_SCRIPT_PATH,
  INSPECT_SCRIPT_PATH,
  loadSiteConfig,
} from "./lib/config.mjs"
import { createHealthHandler } from "./lib/health.mjs"
import {
  INSPECT_COLLECT_PATH,
  INSPECT_DRAIN_PATH,
  INSPECT_REPLAY_PATH,
  INSPECT_REPLAY_SCRIPT_URL,
  INSPECT_SCRIPT_URL,
  createInspector,
} from "./lib/inspect.mjs"
import { createProxyHandler } from "./lib/proxy.mjs"
import { createStaticHandler } from "./lib/static.mjs"
import { errorPage, log, matchRedirect } from "./lib/util.mjs"

const BIND_HOST = process.env.N8CODE_SITE_HOST || "0.0.0.0"
const PORT = Number(process.env.N8CODE_SITE_PORT || 8080)
const HEALTH_PATH = "/__n8code/health"

let config
let inspect
let startedAt = Date.now()

function applyHeaders(res) {
  res.setHeader("X-Content-Type-Options", "nosniff")
  res.setHeader("Referrer-Policy", "strict-origin-when-cross-origin")
  for (const [key, value] of Object.entries(config.headers || {})) res.setHeader(key, value)
}

function sendError(res, status, title, detail) {
  const body = errorPage(title, detail)
  res.statusCode = status
  res.setHeader("Content-Type", "text/html; charset=utf-8")
  res.setHeader("Cache-Control", "no-store")
  applyHeaders(res)
  res.end(body)
}

const { handleStatic } = createStaticHandler({
  getConfig: () => config,
  getInspect: () => inspect,
  applyHeaders,
  sendError,
})
const { handleService, handleUpgrade } = createProxyHandler({
  getConfig: () => config,
  getInspect: () => inspect,
  sendError,
  log,
})
const { handleHealth } = createHealthHandler({
  getConfig: () => config,
  getStartedAt: () => startedAt,
})

const server = http.createServer((req, res) => {
  if (req.url === HEALTH_PATH || req.url?.startsWith(`${HEALTH_PATH}?`)) {
    handleHealth(res)
    return
  }
  const requestPath = String(req.url || "").split("?")[0]
  if (requestPath === INSPECT_SCRIPT_URL && (req.method === "GET" || req.method === "HEAD")) {
    inspect.handleInspectScript(res)
    return
  }
  if (
    requestPath === INSPECT_REPLAY_SCRIPT_URL &&
    (req.method === "GET" || req.method === "HEAD")
  ) {
    inspect.handleInspectReplayScript(res)
    return
  }
  if (requestPath === INSPECT_COLLECT_PATH && req.method === "POST") {
    inspect.handleInspectCollect(req, res).catch((error) => {
      log(`inspect collect failed: ${error.message}`)
      if (!res.headersSent) {
        res.statusCode = 500
        res.end()
      }
    })
    return
  }
  if (requestPath === INSPECT_REPLAY_PATH && req.method === "POST") {
    inspect.handleInspectReplayCollect(req, res).catch((error) => {
      log(`inspect replay collect failed: ${error.message}`)
      if (!res.headersSent) {
        res.statusCode = 500
        res.end()
      }
    })
    return
  }
  if (requestPath === INSPECT_DRAIN_PATH && req.method === "POST") {
    inspect.handleInspectDrain(req, res)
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
server.on("upgrade", (req, socket, head) => handleUpgrade(req, socket, head))
server.requestTimeout = 60_000
server.headersTimeout = 65_000
server.keepAliveTimeout = 65_000

function shutdown(signal) {
  log(`${signal}; shutting down`)
  inspect.shutdownLive()
  void inspect.flushInspect()
  void inspect.flushReplay()
  server.close(() => process.exit(0))
  setTimeout(() => process.exit(0), 5_000).unref()
}
process.on("SIGTERM", () => shutdown("SIGTERM"))
process.on("SIGINT", () => shutdown("SIGINT"))

try {
  const loaded = loadSiteConfig({
    configPath: CONFIG_PATH,
    inspectScriptPath: INSPECT_SCRIPT_PATH,
    inspectReplayScriptPath: INSPECT_REPLAY_SCRIPT_PATH,
    log,
  })
  config = loaded.config
  inspect = createInspector({
    getConfig: () => config,
    getInspectScript: () => loaded.inspectScript,
    getReplayScript: () => loaded.inspectReplayScript,
    log,
  })
} catch (error) {
  console.error(`[n8code-site] ${error.message}`)
  process.exit(1)
}

server.listen(PORT, BIND_HOST, () => {
  startedAt = Date.now()
  log(`listening on ${BIND_HOST}:${PORT} (${config.kind})`)
  if (inspect.replayActive()) inspect.connectInspectLive()
})
