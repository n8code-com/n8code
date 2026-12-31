import assert from "node:assert/strict"
import { spawn, spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const HELPER = path.join(ROOT, "workspace/agent/n8code-terminal-history.mjs")

function tempRoot() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "n8code-terminal-history-"))
}

function run(root, args, input) {
  const result = spawnSync(process.execPath, [HELPER, ...args], {
    input,
    encoding: "utf8",
    env: { ...process.env, N8CODE_TERMINAL_HISTORY_ROOT: root },
  })
  assert.equal(result.status, 0, result.stderr || result.stdout)
  return JSON.parse(result.stdout.trim().split("\n").pop())
}

function append(root, session, text) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [HELPER, "append", "--session", session], {
      env: { ...process.env, N8CODE_TERMINAL_HISTORY_ROOT: root },
      stdio: ["pipe", "ignore", "pipe"],
    })
    child.on("error", reject)
    child.on("close", () => resolve())
    child.stdin.end(text)
  })
}

test("terminal history stores raw/plain pages, searches, and clears", async () => {
  const root = tempRoot()
  try {
    assert.equal(run(root, ["info", "--session", "n8code-test"]).totalLines, 0)
    await append(root, "n8code-test", "first line\nsecond \u001b[31mred\u001b[0m\n")
    const info = run(root, ["info", "--session", "n8code-test"])
    assert.equal(info.totalLines, 2)
    const tail = run(root, ["tail", "--session", "n8code-test", "--lines", "1"])
    assert.match(tail.data, /second .*red/)
    assert.equal(tail.totalLines, 2)
    assert.equal(tail.truncated, true)
    const all = run(root, ["page", "--session", "n8code-test", "--limit", "10"])
    assert.deepEqual(
      all.lines.map((line) => line.text),
      ["first line", "second red"],
    )
    assert.equal(all.hasMore, false)
    const search = run(root, [
      "search",
      "--session",
      "n8code-test",
      "--query",
      "red",
    ])
    assert.deepEqual(search.matches, [{ line: 1, text: "second red" }])
    assert.equal(run(root, ["clear", "--session", "n8code-test"]).ok, true)
    assert.equal(run(root, ["info", "--session", "n8code-test"]).totalLines, 0)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test("terminal history rotates segments and pages across them", async () => {
  const root = tempRoot()
  try {
    const lines = Array.from({ length: 2500 }, (_, index) => `line-${index}`).join(
      "\n",
    )
    await append(root, "n8code-rotate", `${lines}\n`)
    const info = run(root, ["info", "--session", "n8code-rotate"])
    assert.equal(info.totalLines, 2500)
    assert.ok(info.segments >= 2)
    const page = run(root, [
      "page",
      "--session",
      "n8code-rotate",
      "--before",
      "1200",
      "--limit",
      "3",
    ])
    assert.deepEqual(
      page.lines.map((line) => [line.line, line.text]),
      [
        [1197, "line-1197"],
        [1198, "line-1198"],
        [1199, "line-1199"],
      ],
    )
    assert.equal(page.hasMore, true)
    assert.equal(page.hasNewer, true)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test("terminal history seeds an existing session only once", () => {
  const root = tempRoot()
  try {
    const first = run(root, ["seed", "--session", "n8code-seed"], "old one\nold two\n")
    assert.equal(first.seeded, true)
    assert.equal(first.lines, 2)
    const second = run(root, ["seed", "--session", "n8code-seed"], "new\n")
    assert.equal(second.skipped, true)
    const page = run(root, ["page", "--session", "n8code-seed", "--limit", "10"])
    assert.deepEqual(
      page.lines.map((line) => line.text),
      ["old one", "old two"],
    )
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})
