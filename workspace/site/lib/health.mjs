import fs from "node:fs"
import net from "node:net"
import path from "node:path"

export function createHealthHandler({ getConfig, getStartedAt }) {
  function probeServicePort(port, callback) {
    const socket = net.connect(port, "127.0.0.1")
    let settled = false
    const finish = (ok, error) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      socket.destroy()
      callback(ok, error)
    }
    const timer = setTimeout(() => finish(false, "upstream timeout"), 1500)
    socket.once("connect", () => finish(true))
    socket.once("error", (error) => finish(false, error.message))
  }

  function respondHealth(res, statusCode, payload) {
    res.statusCode = statusCode
    res.setHeader("Content-Type", "application/json")
    res.setHeader("Cache-Control", "no-store")
    res.end(JSON.stringify(payload))
  }

  function handleHealth(res) {
    const config = getConfig()
    const base = { uptimeSeconds: Math.floor((Date.now() - getStartedAt()) / 1000) }
    if (config.kind === "service") {
      probeServicePort(config.servicePort, (ok, error) => {
        if (ok) respondHealth(res, 200, { ok: true, ...base })
        else respondHealth(res, 503, { ok: false, ...base, error: error || "app not ready" })
      })
      return
    }
    const indexPath = path.join(config.root, config.index)
    let ready = false
    try {
      ready = fs.statSync(indexPath).isFile()
    } catch {
      ready = false
    }
    if (ready) respondHealth(res, 200, { ok: true, ...base })
    else respondHealth(res, 503, { ok: false, ...base, error: `${config.index} is not deployed yet` })
  }

  return { handleHealth }
}
