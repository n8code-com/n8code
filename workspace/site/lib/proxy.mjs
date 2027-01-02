import http from "node:http"
import net from "node:net"
import { pipeline } from "node:stream"
import { decodeHtmlBody } from "./util.mjs"

const MAX_INJECT_BYTES = 1024 * 1024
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

export function createProxyHandler({ getConfig, getInspect, sendError, log }) {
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
      getInspect().inspectActive() &&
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
        const body = Buffer.from(getInspect().injectInspect(decoded.toString("utf8")), "utf8")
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
    const config = getConfig()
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
    const config = getConfig()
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

  return { handleService, handleUpgrade }
}
