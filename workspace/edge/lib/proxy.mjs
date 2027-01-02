import http from "node:http"
import net from "node:net"

const PROXY_TIMEOUT_MS = 30_000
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

export function createEdgeProxy({ routeTable, log }) {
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
    return routeTable.normalizeHost(req.headers.host)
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
    const route = host ? routeTable.get(host) : null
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
    const route = host ? routeTable.get(host) : null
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

  return { handleProxy, handleUpgrade }
}
