import fsp from "node:fs/promises"
import path from "node:path"
import zlib from "node:zlib"

export const MAX_RANGE_BYTES = 16 * 1024 * 1024

export function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}


export function matchRedirect(req, redirects) {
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


export function hostHeader(req) {
  return String(req.headers.host || "")
    .toLowerCase()
    .replace(/:\d+$/, "")
    .replace(/\.$/, "")
}


export function sanitizeHeaders(value) {
  const output = {}
  if (!value || typeof value !== "object") return output
  for (const [key, raw] of Object.entries(value)) {
    if (!/^[A-Za-z0-9-]{1,64}$/.test(key)) continue
    if (typeof raw !== "string" || raw.length > 1024 || /[\r\n]/.test(raw)) continue
    output[key] = raw
  }
  return output
}


export function errorPage(title, detail) {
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


export function safeUrlPath(rawUrl) {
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

export function safeRedirectLocation(pathname, rawUrl) {
  const encoded = pathname
    .split("/")
    .map((segment) => encodeURIComponent(segment))
    .join("/")
  if (encoded.startsWith("//")) return "/"
  const queryIndex = String(rawUrl || "").indexOf("?")
  const query = queryIndex >= 0 ? String(rawUrl).slice(queryIndex) : ""
  return `${encoded}/${query}`
}


export function insideRoot(root, candidate) {
  const relative = path.relative(root, candidate)
  return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative))
}

export async function realInsideRoot(root, candidate) {
  try {
    const realRoot = await fsp.realpath(root)
    const realCandidate = await fsp.realpath(candidate)
    return insideRoot(realRoot, realCandidate)
  } catch {
    return false
  }
}


export function etag(stat) {
  return `W/"${stat.size.toString(16)}-${Math.floor(stat.mtimeMs).toString(16)}"`
}

export function cacheControl(pathname, index, preset) {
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


export function parseRange(header, size) {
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


export function decodeHtmlBody(buffer, encoding) {
  const value = String(encoding || "").trim().toLowerCase()
  if (!value || value === "identity") return buffer
  if (value === "gzip" || value === "x-gzip") return zlib.gunzipSync(buffer)
  if (value === "deflate") return zlib.inflateSync(buffer)
  if (value === "br") return zlib.brotliDecompressSync(buffer)
  throw new Error(`unsupported content-encoding ${value}`)
}


export function log(...args) {
  console.log(new Date().toISOString(), ...args)
}
