import { spawn } from "node:child_process"
import crypto from "node:crypto"
import fs from "node:fs"
import path from "node:path"
import { removeFile, sshBaseArgs, writeTempKey } from "./config.mjs"

const CONTROL_DIR = "/tmp/n8code-relay-ssh"
const MASTER_IDLE_MS = 5 * 60_000

try {
  fs.mkdirSync(CONTROL_DIR, { recursive: true, mode: 0o700 })
} catch {
  // The directory may already exist.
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

export { ensureControlMaster, retainMaster, releaseMaster }
