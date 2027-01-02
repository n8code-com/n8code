import fs from "node:fs"
import path from "node:path"
import process from "node:process"

const RELAY_ENV_FILE = process.env.N8CODE_RELAY_ENV || "/run/n8code-relay/relay.env"

export function log(message) {
  console.error(`[n8code-relay] ${message}`)
}

export function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

export function sshForwardDestination(host, port) {
  const value = String(host)
  if (value.includes(":") && !value.startsWith("[")) {
    return `[${value}]:${Number(port)}`
  }
  return `${value}:${Number(port)}`
}

// OpenSSH prints channel-open failures to stderr just before the -W child exits
// (for example "channel 0: open failed: connect failed: Connection refused").
// Keep that reason so the edge can report a stopped dev server accurately
// instead of turning it into an opaque socket hang up.
export function streamFailureMessage(stderr) {
  const text = String(stderr || "")
  if (!text) return ""
  const line = text
    .split(/\r?\n/)
    .map((entry) => entry.trim())
    .find((entry) =>
      /channel \d+: open failed: connect failed:.*(connection refused|no route to host|network is unreachable|timed out)/i.test(
        entry,
      ),
    )
  return line ? line.slice(0, 400) : ""
}

export function parseEnvText(text) {
  const values = {}
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim()
    if (!trimmed || trimmed.startsWith("#")) continue
    const eq = trimmed.indexOf("=")
    if (eq <= 0) continue
    const key = trimmed.slice(0, eq).trim()
    let value = trimmed.slice(eq + 1).trim()
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1)
    }
    values[key] = value
  }
  return values
}

export function readConfig() {
  let values = {}
  try {
    values = parseEnvText(fs.readFileSync(RELAY_ENV_FILE, "utf8"))
  } catch {
    return undefined
  }
  const nodeId = (values.N8CODE_NODE_ID || process.env.N8CODE_NODE_ID || "").trim()
  const token = (values.N8CODE_RELAY_TOKEN || process.env.N8CODE_RELAY_TOKEN || "").trim()
  const edgesRaw = (values.N8CODE_RELAY_EDGES || process.env.N8CODE_RELAY_EDGES || "").trim()
  if (!nodeId || !token || !edgesRaw) return undefined
  const edges = []
  for (const part of edgesRaw.split(",")) {
    const raw = part.trim().replace(/\/+$/, "")
    if (!raw) continue
    let url
    try {
      const parsed = new URL(raw)
      if (parsed.protocol === "https:") parsed.protocol = "wss:"
      else if (parsed.protocol === "http:") parsed.protocol = "ws:"
      else if (parsed.protocol !== "wss:" && parsed.protocol !== "ws:") continue
      parsed.pathname = `${parsed.pathname.replace(/\/+$/, "")}/api/host-agent/connect`
      url = parsed.toString()
    } catch {
      continue
    }
    if (!edges.includes(url)) edges.push(url)
  }
  if (edges.length === 0) return undefined
  return { nodeId, token, edges }
}

let keyCounter = 0

export function writeTempKey(privateKey) {
  keyCounter += 1
  const file = path.join(
    "/tmp",
    `n8code-relay-${process.pid}-${Date.now()}-${keyCounter}.key`,
  )
  fs.writeFileSync(file, privateKey.endsWith("\n") ? privateKey : `${privateKey}\n`, {
    mode: 0o600,
  })
  try {
    fs.chmodSync(file, 0o600)
  } catch {
    // Ignore.
  }
  return file
}

export function removeFile(file) {
  try {
    fs.unlinkSync(file)
  } catch {
    // Already gone.
  }
}

export function sshBaseArgs(keyPath, sshPort) {
  return [
    "-i",
    keyPath,
    "-p",
    String(sshPort),
    "-o",
    "BatchMode=yes",
    "-o",
    "IdentitiesOnly=yes",
    "-o",
    "PreferredAuthentications=publickey",
    "-o",
    "StrictHostKeyChecking=no",
    "-o",
    "UserKnownHostsFile=/dev/null",
    "-o",
    "LogLevel=ERROR",
    "-o",
    "ConnectTimeout=10",
    "-o",
    "ServerAliveInterval=15",
    "-o",
    "ServerAliveCountMax=40",
  ]
}
