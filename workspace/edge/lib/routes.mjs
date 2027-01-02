import fs from "node:fs"

const ROUTES_PATH = process.env.N8CODE_EDGE_ROUTES || "/etc/n8code/routes.json"
export const ROUTE_POLL_MS = 2_000
const MAX_ROUTE_BYTES = 4 * 1024 * 1024
const TARGET_PORT = 8080
const PRIVATE_TARGET = /^(10\.|127\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)/
// Production routes always point at a site container on the private bridge.
// Loopback is only for local smoke tests; allowing it in production would let
// a bad route point the edge at itself.
const ALLOW_LOOPBACK = process.env.N8CODE_EDGE_ALLOW_LOOPBACK === "1"

export function createRouteTable({ log }) {
  let routes = new Map()
  let routeMtime = 0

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

  return {
    loadRoutes,
    normalizeHost,
    get: (host) => routes.get(host),
    has: (host) => routes.has(host),
  }
}

export const routesPath = ROUTES_PATH
