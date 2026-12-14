import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const PORT = 18081
const ASK_PORT = 18082

async function waitFor(url, attempts = 100) {
  for (let i = 0; i < attempts; i += 1) {
    try {
      const response = await fetch(url)
      if (response.ok) return response
    } catch {
      // not listening yet
    }
    await new Promise((resolve) => setTimeout(resolve, 100))
  }
  throw new Error(`timed out waiting for ${url}`)
}

test("edge router only serves verified non-loopback routes", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "n8code-router-"))
  const routesPath = path.join(dir, "routes.json")
  fs.writeFileSync(
    routesPath,
    JSON.stringify({
      routes: {
        "example.test": { target: "127.0.0.1:8080", siteId: "site_1", kind: "static" },
        "bad.test": { target: "8.8.8.8:8080", siteId: "site_2" },
      },
    }),
  )
  const child = spawn(process.execPath, [path.join(ROOT, "workspace/edge/router.mjs")], {
    env: {
      ...process.env,
      N8CODE_EDGE_ROUTES: routesPath,
      N8CODE_EDGE_PORT: String(PORT),
      N8CODE_EDGE_ASK_PORT: String(ASK_PORT),
      N8CODE_EDGE_HOST: "127.0.0.1",
      N8CODE_EDGE_ASK_HOST: "127.0.0.1",
      N8CODE_EDGE_ALLOW_LOOPBACK: "0",
    },
    stdio: ["ignore", "pipe", "pipe"],
  })
  try {
    const health = await waitFor(`http://127.0.0.1:${PORT}/__n8code/health`)
    const body = await health.json()
    assert.equal(body.ok, true)
    assert.equal("routes" in body, false)
    assert.equal("siteId" in body, false)

    // The loopback target is rejected, so the route table is empty.
    const unknown = await fetch(`http://127.0.0.1:${PORT}/`, {
      headers: { host: "example.test" },
    })
    assert.equal(unknown.status, 404)
    assert.match(await unknown.text(), /Site not found/)

    const ask = await fetch(`http://127.0.0.1:${ASK_PORT}/?domain=example.test`)
    assert.equal(ask.status, 404)

    // A malformed query must not crash the ask server.
    const malformed = await fetch(`http://127.0.0.1:${ASK_PORT}/?domain=%5B`)
    assert.equal(malformed.status, 404)
    const stillAlive = await waitFor(`http://127.0.0.1:${ASK_PORT}/__n8code/health`)
    assert.equal(stillAlive.status, 200)
  } finally {
    child.kill("SIGTERM")
    fs.rmSync(dir, { recursive: true, force: true })
  }
})
