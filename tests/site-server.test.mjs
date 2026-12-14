import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import fs from "node:fs"
import http from "node:http"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const PORT = 18091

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

function rawRequest(port, requestPath) {
  return new Promise((resolve, reject) => {
    const request = http.request(
      { host: "127.0.0.1", port, method: "GET", path: requestPath },
      (response) => {
        response.resume()
        response.on("end", () => resolve(response))
      },
    )
    request.on("error", reject)
    request.end()
  })
}

test("static site serves inside its root and rejects escapes", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "n8code-site-"))
  const siteRoot = path.join(dir, "site")
  fs.mkdirSync(path.join(siteRoot, "sub"), { recursive: true })
  fs.writeFileSync(path.join(siteRoot, "index.html"), "site index")
  fs.writeFileSync(path.join(siteRoot, "sub", "page.txt"), "page body")
  fs.writeFileSync(path.join(dir, "secret.txt"), "do not serve")
  fs.writeFileSync(
    path.join(dir, "site.json"),
    JSON.stringify({
      siteId: "site_test",
      kind: "static",
      root: siteRoot,
      spa: false,
      notFound: "",
    }),
  )

  const child = spawn(process.execPath, [path.join(ROOT, "workspace/site/server.mjs")], {
    env: {
      ...process.env,
      N8CODE_SITE_CONFIG: path.join(dir, "site.json"),
      N8CODE_SITE_ROOT_PREFIX: siteRoot,
      N8CODE_SITE_PORT: String(PORT),
      N8CODE_SITE_HOST: "127.0.0.1",
    },
    stdio: ["ignore", "pipe", "pipe"],
  })

  try {
    await waitFor(`http://127.0.0.1:${PORT}/__n8code/health`)

    const home = await fetch(`http://127.0.0.1:${PORT}/`)
    assert.equal(home.status, 200)
    assert.equal(await home.text(), "site index")

    const page = await fetch(`http://127.0.0.1:${PORT}/sub/page.txt`)
    assert.equal(page.status, 200)
    assert.equal(await page.text(), "page body")

    const health = await (await fetch(`http://127.0.0.1:${PORT}/__n8code/health`)).json()
    assert.equal(health.ok, true)
    assert.equal("siteId" in health, false)

    const redirect = await rawRequest(PORT, "/sub")
    assert.equal(redirect.statusCode, 308)
    assert.equal(redirect.headers.location, "/sub/")

    // Scheme-relative paths must not become an open redirect.
    const evil = await rawRequest(PORT, "//evil.example/")
    assert.ok(evil.statusCode >= 400)

    // Encoded traversal never leaves the site root.
    const traversal = await fetch(`http://127.0.0.1:${PORT}/..%2fsecret.txt`)
    const text = await traversal.text()
    assert.equal(text.includes("do not serve"), false)

    const hidden = await fetch(`http://127.0.0.1:${PORT}/.git/config`)
    assert.equal(hidden.status, 404)
  } finally {
    child.kill("SIGTERM")
    fs.rmSync(dir, { recursive: true, force: true })
  }
})
