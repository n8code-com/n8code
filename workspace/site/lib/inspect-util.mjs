import crypto from "node:crypto"

export function classifyUserAgent(raw) {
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

export function readLimitedBody(req, limit) {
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

export function normalizeInspectPath(value) {
  let raw = String(value || "/")
  const cut = raw.search(/[?#]/)
  if (cut >= 0) raw = raw.slice(0, cut)
  if (!raw.startsWith("/")) raw = `/${raw}`
  raw = replaceControlChars(raw, "")
  return raw.slice(0, 255) || "/"
}

export function inspectReferrer(raw, siteHost) {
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

export function normalizeInspectText(value, max) {
  return replaceControlChars(String(value || ""), " ").slice(0, max)
}

export function sanitizeSessionId(value) {
  const sid = String(value || "").trim()
  return /^[A-Za-z0-9_-]{6,64}$/.test(sid) ? sid : ""
}

export function inspectClientInfo(req, token) {
  const ua = req.headers["user-agent"] || ""
  const parsed = classifyUserAgent(ua)
  const forwarded = String(req.headers["x-forwarded-for"] || "")
  const ip = (forwarded.split(",")[0] || req.socket.remoteAddress || "").trim()
  const day = new Date().toISOString().slice(0, 10)
  const visitor = crypto
    .createHash("sha256")
    .update(`${token}|${day}|${ip}|${ua}`)
    .digest("hex")
    .slice(0, 32)
  return { ...parsed, visitor }
}
