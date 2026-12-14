#!/usr/bin/env node
/**
 * N8code workspace agent.
 *
 * Runs inside the golden image. It reports health, activity and listening ports
 * to the local machine and, when a public control plane URL is configured,
 * sends periodic heartbeats.
 */
import http from "node:http"
import fs from "node:fs"
import os from "node:os"
import { execSync } from "node:child_process"

const envFile = "/etc/n8code/agent.env"
const env = { ...process.env }

if (fs.existsSync(envFile)) {
  for (const line of fs.readFileSync(envFile, "utf8").split("\n")) {
    const match = line.match(/^\s*([A-Z0-9_]+)=(.*)\s*$/)
    if (match) env[match[1]] = match[2]
  }
}

const workspaceId = env.N8CODE_WORKSPACE_ID ?? "unknown"
const agentToken = env.N8CODE_AGENT_TOKEN ?? ""
const controlPlaneUrl = (env.N8CODE_CONTROL_PLANE_URL ?? "").replace(/\/$/, "")
const port = Number(env.N8CODE_AGENT_PORT ?? 8788)
const startedAt = Date.now()

function json(res, status, body) {
  const payload = JSON.stringify(body)
  res.writeHead(status, {
    "content-type": "application/json",
    "content-length": Buffer.byteLength(payload),
    "cache-control": "no-store",
  })
  res.end(payload)
}

function ports() {
  try {
    const output = execSync("ss -tlnp 2>/dev/null || true", { encoding: "utf8" })
    return output
      .split("\n")
      .slice(1)
      .map((line) => {
        const parts = line.trim().split(/\s+/)
        const local = parts[3] ?? ""
        const process = parts[5] ?? ""
        const match = local.match(/:(\d+)$/)
        return match ? { port: Number(match[1]), address: local, process } : null
      })
      .filter(Boolean)
  } catch {
    return []
  }
}

function activity() {
  let load = "0 0 0"
  try {
    load = fs.readFileSync("/proc/loadavg", "utf8").trim().split(" ").slice(0, 3).join(" ")
  } catch {
    // ignore
  }
  let sshSessions = 0
  try {
    sshSessions = execSync("who 2>/dev/null | wc -l", { encoding: "utf8" }).trim() | 0
  } catch {
    // ignore
  }
  return {
    workspaceId,
    uptimeSeconds: Math.round((Date.now() - startedAt) / 1000),
    load,
    sshSessions,
    hostname: os.hostname(),
    ports: ports(),
  }
}

async function post(path, body, headers = {}) {
  if (!controlPlaneUrl) return
  if (/127\.0\.0\.1|localhost/.test(controlPlaneUrl)) return
  try {
    await fetch(`${controlPlaneUrl}${path}`, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers },
      body: JSON.stringify(body ?? {}),
      signal: AbortSignal.timeout(8000),
    })
  } catch {
    // Offline is normal; the desktop keeps working.
  }
}

async function heartbeat() {
  await post(
    `/api/workspaces/${workspaceId}/heartbeat`,
    { at: new Date().toISOString(), activity: activity() },
    { "x-n8code-agent-token": agentToken },
  )
}

const server = http.createServer(async (req, res) => {
  let url
  try {
    url = new URL(req.url ?? "/", "http://localhost")
  } catch {
    return json(res, 400, { error: "bad_request" })
  }

  if (req.method === "GET" && url.pathname === "/health") {
    return json(res, 200, {
      ok: true,
      workspaceId,
      uptimeSeconds: Math.round((Date.now() - startedAt) / 1000),
      hostname: os.hostname(),
    })
  }

  if (req.method === "GET" && url.pathname === "/ports") {
    return json(res, 200, { ports: ports() })
  }

  if (req.method === "GET" && url.pathname === "/activity") {
    return json(res, 200, activity())
  }

  if (req.method === "POST" && url.pathname === "/prepare-sleep") {
    try {
      execSync("sync")
    } catch {
      // ignore
    }
    return json(res, 200, { ok: true })
  }

  return json(res, 404, { error: "not_found" })
})

server.listen(port, "127.0.0.1", () => {
  console.log(`[agent] listening on 127.0.0.1:${port} workspace=${workspaceId}`)
})

setInterval(() => void heartbeat(), 30_000)
void heartbeat()
