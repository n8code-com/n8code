import fs from "node:fs"
import path from "node:path"
import { insideRoot, sanitizeHeaders } from "./util.mjs"

const CONFIG_PATH = process.env.N8CODE_SITE_CONFIG || "/etc/n8code/site.json"
const INSPECT_SCRIPT_PATH = process.env.N8CODE_INSPECT_SCRIPT || "/opt/n8code/site/inspect.js"
const INSPECT_REPLAY_SCRIPT_PATH =
  process.env.N8CODE_INSPECT_REPLAY_SCRIPT || "/opt/n8code/site/inspect-replay.js"
export const MAX_CONFIG_BYTES = 1024 * 1024
export const SITE_ROOT_PREFIX = process.env.N8CODE_SITE_ROOT_PREFIX || "/srv/n8code-site"

export function loadSiteConfig({
  configPath,
  inspectScriptPath,
  inspectReplayScriptPath,
  log,
}) {
  let inspectScript = null
  let inspectReplayScript = null
  let result
  let raw
  try {
    const stat = fs.statSync(configPath)
    if (!stat.isFile() || stat.size > MAX_CONFIG_BYTES) {
      throw new Error(`${configPath} is not a small regular file`)
    }
    raw = fs.readFileSync(configPath, "utf8")
  } catch (error) {
    throw new Error(`cannot read ${configPath}: ${error.message}`)
  }
  let parsed
  try {
    parsed = JSON.parse(raw)
  } catch (error) {
    throw new Error(`${configPath} is not valid JSON: ${error.message}`)
  }
  const kind = parsed.kind === "service" ? "service" : "static"
  const siteId = typeof parsed.siteId === "string" ? parsed.siteId : ""
  if (!siteId) throw new Error("siteId is required")
  const inspect = sanitizeInspect(parsed.inspect, siteId)
  if (inspect) {
    try {
      const source = fs.readFileSync(inspectScriptPath, "utf8")
      if (source.length > 0) inspectScript = source
      else log(`inspect script ${inspectScriptPath} is empty; inspect disabled`)
    } catch (error) {
      log(`inspect enabled but ${inspectScriptPath} could not be read: ${error.message}`)
    }
    if (inspect.replay) {
      try {
        const source = fs.readFileSync(inspectReplayScriptPath, "utf8")
        if (source.length > 0) inspectReplayScript = source
        else log(`replay script ${inspectReplayScriptPath} is empty; replay disabled`)
      } catch (error) {
        log(`replay enabled but ${inspectReplayScriptPath} could not be read: ${error.message}`)
      }
    }
  }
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
    result = {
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
      ...(inspect ? { inspect } : {}),
    }
  } else {
    const servicePort = Number(parsed.servicePort)
    if (!Number.isInteger(servicePort) || servicePort < 1024 || servicePort > 65535) {
      throw new Error("servicePort must be an integer between 1024 and 65535")
    }
    result = {
      kind,
      siteId,
      servicePort,
      headers: sanitizeHeaders(parsed.headers),
      redirects: sanitizeRedirects(parsed.redirects),
      ...(inspect ? { inspect } : {}),
    }
  }
  log(`loaded ${kind} site ${siteId}`)
  return { config: result, inspectScript, inspectReplayScript }
}


function sanitizeInspect(value, siteId) {
  if (!value || typeof value !== "object" || value.enabled !== true) return undefined
  const token = typeof value.token === "string" ? value.token.trim() : ""
  const endpoint =
    typeof value.endpoint === "string" && /^https?:\/\//i.test(value.endpoint)
      ? value.endpoint.replace(/\/+$/, "")
      : ""
  if (!token || !endpoint) return undefined
  return {
    enabled: true,
    siteId,
    token,
    endpoint,
    consentRequired: value.consentRequired === true,
    replay: value.replay === true,
  }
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


export { CONFIG_PATH, INSPECT_SCRIPT_PATH, INSPECT_REPLAY_SCRIPT_PATH }
