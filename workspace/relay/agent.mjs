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
import {
  log,
  readConfig,
  removeFile,
  sleep,
  sshBaseArgs,
  sshForwardDestination,
  streamFailureMessage,
  writeTempKey,
} from "./lib/config.mjs"
import { ensureControlMaster, releaseMaster, retainMaster } from "./lib/ssh-master.mjs"

const ALLOWED_EXEC = new Set(["cat /proc/net/tcp /proc/net/tcp6 2>/dev/null"])
const MAX_STREAMS = 256
const MAX_EXEC_OUTPUT = 512 * 1024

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
