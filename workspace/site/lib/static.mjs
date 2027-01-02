import fs from "node:fs"
import fsp from "node:fs/promises"
import path from "node:path"
import { pipeline } from "node:stream"
import {
  cacheControl,
  etag,
  hostHeader,
  insideRoot,
  parseRange,
  realInsideRoot,
  safeRedirectLocation,
  safeUrlPath,
} from "./util.mjs"

const MAX_INJECT_BYTES = 1024 * 1024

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

export function createStaticHandler({ getConfig, getInspect, applyHeaders, sendError }) {
  async function serveFile(
    req,
    res,
    filePath,
    pathname,
    root = getConfig().root,
    status = 200,
  ) {
    const config = getConfig()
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
      getInspect().inspectActive() &&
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
        injected = Buffer.from(getInspect().injectInspect(html), "utf8")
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
    const config = getConfig()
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
        (segment) =>
          segment.startsWith(".") && segment !== "" && segment !== ".well-known",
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

  return { handleStatic }
}
