import assert from "node:assert/strict"
import { spawn, spawnSync } from "node:child_process"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const HELPER = path.join(ROOT, "src/n8code-terminal-attach/main.mjs")

function hasTmux() {
  return spawnSync("tmux", ["-V"], { stdio: "ignore" }).status === 0
}

function tmux(socket, args) {
  return spawnSync("tmux", ["-L", socket, ...args], {
    encoding: "utf8",
    timeout: 5_000,
  })
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

async function waitFor(check, timeoutMs = 5_000) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    if (check()) return true
    await sleep(40)
  }
  return check()
}

async function captureAttach(socket, session, needle) {
  const child = spawn(process.execPath, [HELPER, "--socket", socket, session], {
    stdio: ["pipe", "pipe", "pipe"],
  })
  let output = ""
  let stderr = ""
  child.stdout.on("data", (chunk) => {
    output += chunk.toString("utf8")
  })
  child.stderr.on("data", (chunk) => {
    stderr += chunk.toString("utf8")
  })
  try {
    const ok = await waitFor(() => output.includes(needle), 5_000)
    assert.ok(ok, `helper did not paint ${needle}; stderr=${stderr}`)
    return output
  } finally {
    child.stdin.end()
    child.kill("SIGTERM")
    tmux(socket, ["kill-server"])
  }
}

test("attach snapshots sync the outer alternate-screen state", { skip: !hasTmux() }, async () => {
  const altSocket = `n8attach-alt-${process.pid}-${Date.now()}`
  try {
    tmux(altSocket, [
      "new-session",
      "-d",
      "-s",
      "alt",
      "printf '\\033[?1049hALT-SCREEN\\r\\n'; sleep 5",
    ])
    assert.ok(
      await waitFor(
        () =>
          tmux(altSocket, ["display-message", "-p", "-t", "alt", "#{alternate_on}"])
            .stdout.trim() === "1",
      ),
      "alt pane did not enter the alternate screen",
    )
    const output = await captureAttach(altSocket, "alt", "ALT-SCREEN")
    assert.ok(output.includes("\x1b[?1049l\x1b[?1049h"))
  } finally {
    tmux(altSocket, ["kill-server"])
  }

  const mainSocket = `n8attach-main-${process.pid}-${Date.now()}`
  try {
    tmux(mainSocket, [
      "new-session",
      "-d",
      "-s",
      "main",
      "printf 'MAIN-SCREEN\\r\\n'; sleep 5",
    ])
    assert.ok(
      await waitFor(() =>
        tmux(mainSocket, ["capture-pane", "-p", "-t", "main"]).stdout.includes(
          "MAIN-SCREEN",
        ),
      ),
      "main pane did not print its marker",
    )
    const output = await captureAttach(mainSocket, "main", "MAIN-SCREEN")
    assert.ok(output.includes("\x1b[?1049l"))
    assert.ok(!output.includes("\x1b[?1049h"))
  } finally {
    tmux(mainSocket, ["kill-server"])
  }
})
