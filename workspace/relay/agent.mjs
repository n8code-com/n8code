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
import crypto from "node:crypto"
import fs from "node:fs"
import path from "node:path"
import process from "node:process"

const RELAY_ENV_FILE = process.env.N8CODE_RELAY_ENV || "/run/n8code-relay/relay.env"
const ALLOWED_EXEC = new Set(["cat /proc/net/tcp /proc/net/tcp6 2>/dev/null"])
const MAX_STREAMS = 256
const MAX_EXEC_OUTPUT = 512 * 1024
const CONTROL_DIR = "/tmp/n8code-relay-ssh"
const MASTER_IDLE_MS = 5 * 60_000

try {
  fs.mkdirSync(CONTROL_DIR, { recursive: true, mode: 0o700 })
} catch {
  // The directory may already exist.
}

function log(message) {
  console.error(`[n8code-relay] ${message}`)
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function sshForwardDestination(host, port) {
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
function streamFailureMessage(stderr) {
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
    "ServerAliveCountMax=40",
  ]
}

const masterPromises = new Map()
const masterReady = new Set()
const masterTargets = new Map()
const masterLastUsed = new Map()
const masterActive = new Map()

function controlPathFor(workspaceId, privateKey, sshHost, sshPort) {
  const digest = crypto
    .createHash("sha256")
    .update(`${workspaceId || ""}\n${sshHost}\n${sshPort}\n${privateKey}`)
    .digest("hex")
    .slice(0, 32)
  return path.join(CONTROL_DIR, `cm-${digest}.sock`)
}

function retainMaster(controlPath) {
  masterActive.set(controlPath, (masterActive.get(controlPath) || 0) + 1)
  masterLastUsed.set(controlPath, Date.now())
}

function releaseMaster(controlPath) {
  if (!controlPath) return
  const next = (masterActive.get(controlPath) || 0) - 1
  if (next > 0) {
    masterActive.set(controlPath, next)
  } else {
    masterActive.delete(controlPath)
    masterLastUsed.set(controlPath, Date.now())
  }
}

function sshExitCode(args, timeoutMs = 3_000) {
  return new Promise((resolve) => {
    let settled = false
    let child
    const finish = (code) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      resolve(code)
    }
    const timer = setTimeout(() => {
      try {
        child?.kill("SIGKILL")
      } catch {
        // Already gone.
      }
      finish(-1)
    }, timeoutMs)
    timer.unref?.()
    try {
      child = spawn("ssh", args, { stdio: "ignore" })
    } catch {
      finish(-1)
      return
    }
    child.once("error", () => finish(-1))
    child.once("close", (code) => finish(typeof code === "number" ? code : -1))
  })
}

/**
 * One persistent SSH connection (ControlMaster) per workspace target.
 *
 * Opening an OpenSSH process per preview TCP channel creates a fresh login
 * handshake for every asset; a dev page with dozens of modules fires them in
 * parallel and trips the workspace sshd's MaxStartups throttling, which drops
 * logins and turns module requests into "socket hang up" 502s. Establish the
 * master once (serialized), then let each -W/exec client ride that connection.
 */
function ensureControlMaster({ workspaceId, privateKey, sshHost, sshPort }) {
  const controlPath = controlPathFor(workspaceId, privateKey, sshHost, sshPort)
  masterTargets.set(controlPath, `dev@${sshHost}`)
  masterLastUsed.set(controlPath, Date.now())
  if (masterReady.has(controlPath)) {
    try {
      if (fs.existsSync(controlPath)) return Promise.resolve(controlPath)
    } catch {
      // Fall through and rebuild the master.
    }
    masterReady.delete(controlPath)
  }
  const pending = masterPromises.get(controlPath)
  if (pending) return pending
  const promise = (async () => {
    const target = `dev@${sshHost}`
    const checked = await sshExitCode([
      "-O",
      "check",
      "-o",
      `ControlPath=${controlPath}`,
      target,
    ])
    if (checked === 0 && fs.existsSync(controlPath)) {
      masterReady.add(controlPath)
      return controlPath
    }
    try {
      fs.rmSync(controlPath, { force: true })
    } catch {
      // Ignore a stale socket.
    }
    const keyPath = writeTempKey(privateKey)
    try {
      await new Promise((resolve, reject) => {
        const child = spawn(
          "ssh",
          [
            ...sshBaseArgs(keyPath, sshPort),
            "-M",
            "-N",
            "-f",
            "-o",
            `ControlPath=${controlPath}`,
            target,
          ],
          { stdio: ["ignore", "ignore", "ignore"] },
        )
        child.once("error", reject)
        child.once("close", (code) => {
          if (code === 0) resolve()
          else reject(new Error("workspace ssh master failed to start"))
        })
      })
    } finally {
      removeFile(keyPath)
    }
    if (!fs.existsSync(controlPath)) {
      throw new Error("workspace ssh master socket missing")
    }
    masterReady.add(controlPath)
    return controlPath
  })().finally(() => {
    masterPromises.delete(controlPath)
  })
  masterPromises.set(controlPath, promise)
  return promise
}

const masterSweeper = setInterval(() => {
  const now = Date.now()
  for (const [controlPath, lastUsed] of [...masterLastUsed]) {
    if ((masterActive.get(controlPath) || 0) > 0) continue
    if (now - lastUsed < MASTER_IDLE_MS) continue
    const target = masterTargets.get(controlPath) ?? "dev@127.0.0.1"
    masterLastUsed.delete(controlPath)
    masterReady.delete(controlPath)
    masterTargets.delete(controlPath)
    if (!fs.existsSync(controlPath)) continue
    void sshExitCode(["-O", "exit", "-o", `ControlPath=${controlPath}`, target], 2_000)
  }
}, 60_000)
masterSweeper.unref?.()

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
    let pendingOpens = 0
    const cancelledOpens = new Set()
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
      entry.closed = true
      streams.delete(streamId)
      try {
        entry.child.kill("SIGTERM")
      } catch {
        // Already exited.
      }
      removeFile(entry.keyPath)
      releaseMaster(entry.controlPath)
    }
    const cleanup = () => {
      for (const [id, entry] of streams) {
        entry.closed = true
        streams.delete(id)
        try {
          entry.child.kill("SIGTERM")
        } catch {
          // Already exited.
        }
        removeFile(entry.keyPath)
        releaseMaster(entry.controlPath)
      }
      cancelledOpens.clear()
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
            streams.size + pendingOpens >= MAX_STREAMS ||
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
          pendingOpens += 1
          let pendingReleased = false
          const releasePending = () => {
            if (pendingReleased) return
            pendingReleased = true
            pendingOpens -= 1
          }
          void (async () => {
            let keyPath
            let controlPath
            let retained = false
            try {
              controlPath = await ensureControlMaster({
                workspaceId:
                  typeof message.workspaceId === "string" ? message.workspaceId : "",
                privateKey: message.workspaceSshPrivateKey,
                sshHost: message.sshHost,
                sshPort: Number(message.sshPort),
              })
              if (cancelledOpens.delete(id)) {
                releasePending()
                return
              }
              if (streams.has(id)) throw new Error("duplicate stream")
              retainMaster(controlPath)
              retained = true
              keyPath = writeTempKey(message.workspaceSshPrivateKey)
              const args = [
                ...sshBaseArgs(keyPath, Number(message.sshPort)),
                "-o",
                "ControlMaster=auto",
                "-o",
                `ControlPath=${controlPath}`,
                "-W",
                sshForwardDestination(message.destHost, message.destPort),
                `dev@${message.sshHost}`,
              ]
              const child = spawn("ssh", args, { stdio: ["pipe", "pipe", "pipe"] })
              const entry = {
                child,
                keyPath,
                controlPath,
                opened: false,
                closed: false,
              }
              let stderrText = ""
              streams.set(id, entry)
              releasePending()
              child.once("spawn", () => {
                entry.opened = true
                sendJson({ type: "open-ok", id })
              })
              child.once("error", (error) => {
                if (entry.closed) return
                if (!entry.opened) {
                  sendJson({ type: "open-error", id, message: "ssh spawn failed" })
                } else {
                  sendJson({
                    type: "stream-error",
                    id,
                    message:
                      error instanceof Error && error.message
                        ? error.message
                        : "ssh stream failed",
                  })
                }
                closeStream(id)
              })
              child.stdout.on("data", (chunk) => sendBinary(id, chunk))
              child.stdin.on("error", () => undefined)
              child.stderr.on("data", (chunk) => {
                if (stderrText.length >= 2048) return
                stderrText = (stderrText + chunk.toString("utf8")).slice(0, 2048)
              })
              child.on("close", () => {
                if (entry.closed) return
                const failure = streamFailureMessage(stderrText)
                if (!entry.opened) {
                  sendJson({
                    type: "open-error",
                    id,
                    message: failure || "ssh exited before opening",
                  })
                } else if (failure) {
                  sendJson({ type: "stream-error", id, message: failure })
                } else {
                  sendJson({ type: "close", id })
                }
                closeStream(id)
              })
            } catch {
              if (retained) releaseMaster(controlPath)
              if (keyPath) removeFile(keyPath)
              releasePending()
              sendJson({ type: "open-error", id, message: "workspace ssh unavailable" })
            }
          })()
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
          void (async () => {
            let keyPath
            let controlPath
            let retained = false
            try {
              controlPath = await ensureControlMaster({
                workspaceId:
                  typeof message.workspaceId === "string" ? message.workspaceId : "",
                privateKey: message.workspaceSshPrivateKey,
                sshHost: message.sshHost,
                sshPort: Number(message.sshPort),
              })
              retainMaster(controlPath)
              retained = true
              keyPath = writeTempKey(message.workspaceSshPrivateKey)
              const child = spawn(
                "ssh",
                [
                  ...sshBaseArgs(keyPath, Number(message.sshPort)),
                  "-o",
                  "ControlMaster=auto",
                  "-o",
                  `ControlPath=${controlPath}`,
                  `dev@${message.sshHost}`,
                  message.command,
                ],
                { stdio: ["ignore", "pipe", "pipe"] },
              )
              let stdout = ""
              let truncated = false
              let finished = false
              const finishExec = (code, errorMessage) => {
                if (finished) return
                finished = true
                removeFile(keyPath)
                if (retained) {
                  retained = false
                  releaseMaster(controlPath)
                }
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
              child.on("close", (code) =>
                finishExec(typeof code === "number" ? code : -1),
              )
            } catch {
              if (retained) releaseMaster(controlPath)
              if (keyPath) removeFile(keyPath)
              sendJson({ type: "exec-error", id, message: "workspace ssh unavailable" })
            }
          })()
          return
        }
        case "data":
          return
        case "close": {
          const id = Number(message.id)
          if (!Number.isInteger(id)) return
          if (streams.has(id)) {
            closeStream(id)
          } else if (pendingOpens > 0) {
            if (cancelledOpens.size > 4096) cancelledOpens.clear()
            cancelledOpens.add(id)
          }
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
