// n8code host-local relay agent.
//
// Runs as a shared core container on every workspace host (host network, no
// Docker socket). It dials the regional execution edges outbound over WSS,
// authenticates with a master-signed host token, and lets an edge open a local
// host -> workspace container SSH channel through the tunnel. The edge still
// keeps its direct SSH path as a fallback when the agent is unavailable.
//
// Stateless: only in-memory active streams / OpenSSH child processes; the
// token file comes from core provisioning and no user/workspace data is stored.
import { spawn } from "node:child_process"
import fs from "node:fs"
import path from "node:path"
import process from "node:process"

const RELAY_ENV_FILE = process.env.N8CODE_RELAY_ENV || "/run/n8code-relay/relay.env"
const ALLOWED_EXEC = new Set(["cat /proc/net/tcp /proc/net/tcp6 2>/dev/null"])
const MAX_STREAMS = 256
const MAX_EXEC_OUTPUT = 512 * 1024

function log(message) {
  console.error(`[n8code-relay] ${message}`)
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function parseEnvText(text) {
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

function readConfig() {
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

function writeTempKey(privateKey) {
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

function removeFile(file) {
  try {
    fs.unlinkSync(file)
  } catch {
    // Already gone.
  }
}

function sshBaseArgs(keyPath, sshPort) {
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
    "ServerAliveCountMax=4",
  ]
}

function runEdgeSession(url, config) {
  return new Promise((resolve) => {
    let settled = false
    const finish = () => {
      if (settled) return
      settled = true
      cleanup()
      resolve()
    }
    const streams = new Map()
    let socket
    try {
      socket = new WebSocket(url)
    } catch (error) {
      log(`could not create socket ${url}: ${String(error)}`)
      resolve()
      return
    }
    socket.binaryType = "arraybuffer"

    const sendJson = (payload) => {
      if (socket.readyState !== 1) return
      try {
        socket.send(JSON.stringify(payload))
      } catch {
        // Socket closed mid-send.
      }
    }
    const sendBinary = (streamId, chunk) => {
      if (socket.readyState !== 1) return
      const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
      const frame = Buffer.allocUnsafe(4 + buffer.length)
      frame.writeUInt32BE(streamId, 0)
      buffer.copy(frame, 4)
      try {
        socket.send(frame)
      } catch {
        // Socket closed mid-send.
      }
    }
    const closeStream = (streamId) => {
      const entry = streams.get(streamId)
      if (!entry) return
      streams.delete(streamId)
      try {
        entry.child.kill("SIGTERM")
      } catch {
        // Already exited.
      }
      removeFile(entry.keyPath)
    }
    const cleanup = () => {
      for (const [id, entry] of streams) {
        streams.delete(id)
        try {
          entry.child.kill("SIGTERM")
        } catch {
          // Already exited.
        }
        removeFile(entry.keyPath)
      }
      try {
        socket?.close()
      } catch {
        // Already closed.
      }
    }
    const closeSocket = () => {
      try {
        socket.close()
      } catch {
        // Already closed.
      }
      finish()
    }

    socket.addEventListener("open", () => {
      sendJson({ type: "auth", hostId: config.nodeId, token: config.token })
      log(`connected to ${url}`)
    })
    socket.addEventListener("close", finish)
    socket.addEventListener("error", () => {
      // Close follows; reconnect loop logs connection failures sparsely.
    })

    const handleText = (text) => {
      let message
      try {
        message = JSON.parse(text)
      } catch {
        return
      }
      if (!message || typeof message !== "object") return
      switch (message.type) {
        case "auth-ok":
          return
        case "auth-error":
          log("edge rejected the host relay token")
          closeSocket()
          return
        case "open": {
          const id = Number(message.id)
          if (
            !Number.isInteger(id) ||
            id <= 0 ||
            streams.size >= MAX_STREAMS ||
            typeof message.sshHost !== "string" ||
            !message.sshHost ||
            !Number.isInteger(Number(message.sshPort)) ||
            typeof message.destHost !== "string" ||
            !message.destHost ||
            !Number.isInteger(Number(message.destPort)) ||
            typeof message.workspaceSshPrivateKey !== "string" ||
            !message.workspaceSshPrivateKey
          ) {
            sendJson({ type: "open-error", id, message: "invalid open request" })
            return
          }
          let keyPath
          try {
            keyPath = writeTempKey(message.workspaceSshPrivateKey)
          } catch {
            sendJson({ type: "open-error", id, message: "could not stage workspace key" })
            return
          }
          const args = [
            ...sshBaseArgs(keyPath, Number(message.sshPort)),
            "-W",
            `${message.destHost}:${Number(message.destPort)}`,
            `dev@${message.sshHost}`,
          ]
          const child = spawn("ssh", args, { stdio: ["pipe", "pipe", "pipe"] })
          const entry = { child, keyPath, opened: false }
          streams.set(id, entry)
          child.once("spawn", () => {
            entry.opened = true
            sendJson({ type: "open-ok", id })
          })
          child.once("error", (error) => {
            if (!entry.opened) {
              sendJson({ type: "open-error", id, message: "ssh spawn failed" })
            }
            closeStream(id)
            void error
          })
          child.stdout.on("data", (chunk) => sendBinary(id, chunk))
          child.stdout.on("end", () => sendJson({ type: "close", id }))
          child.stdin.on("error", () => undefined)
          child.stderr.on("data", () => undefined)
          child.on("close", () => {
            if (!entry.opened) {
              sendJson({ type: "open-error", id, message: "ssh exited before opening" })
            } else {
              sendJson({ type: "close", id })
            }
            closeStream(id)
          })
          return
        }
        case "exec": {
          const id = Number(message.id)
          if (
            !Number.isInteger(id) ||
            id <= 0 ||
            typeof message.command !== "string" ||
            !ALLOWED_EXEC.has(message.command) ||
            typeof message.sshHost !== "string" ||
            !message.sshHost ||
            !Number.isInteger(Number(message.sshPort)) ||
            typeof message.workspaceSshPrivateKey !== "string" ||
            !message.workspaceSshPrivateKey
          ) {
            sendJson({ type: "exec-error", id, message: "invalid exec request" })
            return
          }
          let keyPath
          try {
            keyPath = writeTempKey(message.workspaceSshPrivateKey)
          } catch {
            sendJson({ type: "exec-error", id, message: "could not stage workspace key" })
            return
          }
          const child = spawn(
            "ssh",
            [
              ...sshBaseArgs(keyPath, Number(message.sshPort)),
              `dev@${message.sshHost}`,
              message.command,
            ],
            { stdio: ["ignore", "pipe", "pipe"] },
          )
          let stdout = ""
          let truncated = false
          const finishExec = (code, errorMessage) => {
            removeFile(keyPath)
            if (errorMessage) {
              sendJson({ type: "exec-error", id, message: errorMessage })
            } else {
              sendJson({ type: "exec-ok", id, code, stdout: truncated ? "" : stdout })
            }
          }
          child.once("error", () => finishExec(-1, "ssh spawn failed"))
          child.stdout.on("data", (chunk) => {
            if (truncated) return
            stdout += chunk.toString("utf8")
            if (stdout.length > MAX_EXEC_OUTPUT) {
              truncated = true
              stdout = ""
            }
          })
          child.stderr.on("data", () => undefined)
          child.on("close", (code) => finishExec(typeof code === "number" ? code : -1))
          return
        }
        case "data":
          return
        case "close": {
          const id = Number(message.id)
          if (Number.isInteger(id)) closeStream(id)
          return
        }
        default:
          return
      }
    }

    const handleBinary = (data) => {
      if (data.length < 4) return
      const streamId = data.readUInt32BE(0)
      const payload = data.subarray(4)
      const entry = streams.get(streamId)
      if (!entry) return
      try {
        entry.child.stdin.write(payload)
      } catch {
        // Stream closed.
      }
    }

    socket.addEventListener("message", (event) => {
      const data = event.data
      if (typeof data === "string") {
        handleText(data)
        return
      }
      if (data instanceof ArrayBuffer) {
        handleBinary(Buffer.from(data))
        return
      }
      if (ArrayBuffer.isView(data)) {
        handleBinary(Buffer.from(data.buffer, data.byteOffset, data.byteLength))
        return
      }
      if (typeof Blob !== "undefined" && data instanceof Blob) {
        void data.arrayBuffer().then((buffer) => handleBinary(Buffer.from(buffer)))
      }
    })
  })
}

async function edgeLoop(url) {
  let backoff = 1000
  for (;;) {
    const config = readConfig()
    if (!config) {
      await sleep(5000)
      continue
    }
    try {
      await runEdgeSession(url, config)
      backoff = 1000
    } catch (error) {
      log(`relay session error: ${error instanceof Error ? error.message : String(error)}`)
    }
    await sleep(backoff)
    backoff = Math.min(Math.round(backoff * 1.7), 15_000)
  }
}

const loops = new Map()
setInterval(() => {
  const config = readConfig()
  if (!config) return
  for (const url of config.edges) {
    if (loops.has(url)) continue
    loops.set(url, true)
    void edgeLoop(url)
  }
}, 2_000)

// Also start immediately when the token file is already present.
const initial = readConfig()
if (initial) {
  for (const url of initial.edges) {
    loops.set(url, true)
    void edgeLoop(url)
  }
}
