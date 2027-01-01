#!/usr/bin/env node
/**
 * N8code raw terminal attach for tmux sessions (agents and workbench terminals).
 *
 * tmux's normal interactive client redraws the screen with cursor addressing
 * and CSI scroll commands, which never grows the outer xterm scrollback. This
 * helper attaches to the session in control mode (`tmux -C`) and forwards the
 * pane's raw output stream to the outer terminal instead. The workspace history
 * helper records the same raw output through pipe-pane, so the renderer can
 * hydrate recent scrollback before this helper starts.
 *
 * Input keystrokes are forwarded as hex bytes through `send-keys -H`, window
 * resizes are applied with `refresh-client -C`, and the visible tmux screen is
 * written in place after attach/resize. Control mode does not replay the pane
 * screen (nor the application's smcup/rmcup switch), so the first snapshot
 * synchronises the outer terminal's alternate-screen state from
 * `#{alternate_on}` before painting it. Without that a reattach to a running
 * full-screen agent leaves the outer xterm on the primary buffer while the
 * pane is on the alternate screen, accumulating stale rows in scrollback.
 *
 * Every snapshot also re-applies the pane's input modes (mouse tracking and
 * encoding, application cursor keys/keypad, insert and origin modes) from the
 * tmux `mouse_*_flag`/`keypad_*_flag`/`insert_flag`/`origin_flag` formats.
 * Control mode only forwards future `%output`, so an application that enabled
 * mouse reporting before this attach (any reattach/reload to a running TUI,
 * including OpenHands/OpenCode) would otherwise leave the outer xterm with
 * mouse reporting off and clicks would only select text.
 *
 *   n8code-terminal-attach [--socket <tmux-socket>] <tmux-session>
 */
import { spawn, spawnSync } from "node:child_process"

const argv = process.argv.slice(2)
let socket = ""
let session = ""
for (let index = 0; index < argv.length; index += 1) {
  const arg = argv[index]
  if (arg === "--socket") {
    socket = argv[index + 1] || ""
    index += 1
  } else if (!session) {
    session = arg
  }
}
if (!/^[A-Za-z0-9._-]{1,120}$/.test(session)) {
  process.stderr.write("A valid terminal session is required\n")
  process.exit(2)
}
if (socket && !/^[A-Za-z0-9._-]{1,120}$/.test(socket)) {
  process.stderr.write("A valid tmux socket name is required\n")
  process.exit(2)
}

// Strip TMUX so an inherited socket from an outer tmux client cannot redirect
// the attach. Agents use the dedicated `n8code-agent` server selected with
// --socket; workbench terminals use the default server.
const tmuxEnv = { ...process.env }
delete tmuxEnv.TMUX
const tmuxBaseArgs = socket ? ["-L", socket] : []
const tmux = spawn("tmux", [...tmuxBaseArgs, "-C", "attach-session", "-t", session], {
  stdio: ["pipe", "pipe", "ignore"],
  env: tmuxEnv,
})

const stdin = process.stdin
const stdout = process.stdout
const isTty = Boolean(stdin.isTTY && typeof stdin.setRawMode === "function")
const savedRaw = Boolean(isTty && stdin.isRaw)

if (isTty) {
  try {
    stdin.setRawMode(true)
  } catch {
    // The SSH channel may not expose a raw-mode capable tty.
  }
  // Node's raw mode leaves output post-processing enabled, which would turn
  // tmux's CRLF pane output into CRCRLF. Disable OPOST on the PTY so the raw
  // stream reaches xterm byte-for-byte.
  try {
    spawnSync("stty", ["-opost"], {
      stdio: ["inherit", "ignore", "ignore"],
    })
  } catch {
    // Best effort; a normal CRLF stream still renders correctly.
  }
}
stdin.resume()

let closed = false
const controlWrite = (command) => {
  if (closed || !tmux.stdin || tmux.stdin.destroyed) return
  try {
    tmux.stdin.write(`${command}\n`)
  } catch {
    // The control client went away.
  }
}

function currentSize() {
  const cols = Number(stdout.columns) || 80
  const rows = Number(stdout.rows) || 24
  return { cols, rows }
}

let lastSize = { cols: 0, rows: 0 }
const sendSize = () => {
  const size = currentSize()
  if (size.cols === lastSize.cols && size.rows === lastSize.rows) return false
  lastSize = size
  controlWrite(`refresh-client -C ${size.cols}x${size.rows}`)
  return true
}

const sendInput = (buffer) => {
  if (!buffer || buffer.length === 0) return
  // Keep each control command bounded; control mode is line-oriented.
  const maxBytes = 512
  for (let offset = 0; offset < buffer.length; offset += maxBytes) {
    const chunk = buffer.subarray(offset, offset + maxBytes)
    const hex = Array.from(chunk, (byte) => byte.toString(16).padStart(2, "0")).join(" ")
    controlWrite(`send-keys -t '${session}' -H ${hex}`)
  }
}

stdin.on("data", (chunk) => {
  sendInput(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk))
})

let pending = Buffer.alloc(0)
const decodeOutput = (text) => {
  const bytes = []
  for (let index = 0; index < text.length; index += 1) {
    const code = text.charCodeAt(index) & 0xff
    if (code === 0x5c && index + 3 < text.length) {
      const octal = text.slice(index + 1, index + 4)
      if (/^[0-7]{3}$/.test(octal)) {
        bytes.push(Number.parseInt(octal, 8))
        index += 3
        continue
      }
    }
    bytes.push(code)
  }
  return Buffer.from(bytes)
}

const writeOut = (buffer) => {
  if (!buffer || buffer.length === 0) return
  if (!stdout.write(buffer)) tmux.stdout.pause()
}

tmux.stdout.on("data", (chunk) => {
  pending = Buffer.concat([pending, chunk])
  let newline = pending.indexOf(0x0a)
  while (newline !== -1) {
    const line = pending.subarray(0, newline)
    pending = pending.subarray(newline + 1)
    newline = pending.indexOf(0x0a)
    if (!line.length) continue
    const text = line.toString("latin1")
    if (text.startsWith("%output ")) {
      const separator = text.indexOf(" ", 8)
      if (separator !== -1) {
        const data = decodeOutput(text.slice(separator + 1))
        if (data.length > 0) writeOut(data)
      }
      continue
    }
    if (text === "%exit" || text.startsWith("%exit ")) break
  }
})

stdout.on("drain", () => {
  if (!closed) tmux.stdout.resume()
})

stdout.on("error", () => {
  restore()
  process.exit(0)
})

const restore = () => {
  if (closed) return
  closed = true
  if (snapshotTimer !== null) {
    clearTimeout(snapshotTimer)
    snapshotTimer = null
  }
  if (isTty) {
    try {
      stdin.setRawMode(savedRaw)
    } catch {
      // The pty may already be gone.
    }
    try {
      spawnSync("stty", ["opost"], {
        stdio: ["inherit", "ignore", "ignore"],
      })
    } catch {
      // Best effort.
    }
  }
  try {
    tmux.stdin?.end()
  } catch {
    // Already closed.
  }
  try {
    tmux.kill("SIGTERM")
  } catch {
    // Already gone.
  }
}

/**
 * Repaint the current tmux pane screen in place. Control mode only forwards
 * new pane output, so after attach or a resize the outer xterm would otherwise
 * keep stale rows (or stay blank for a fresh agent mount). Absolute cursor
 * positioning with autowrap off updates the visible grid without adding
 * scrollback or scrolling the terminal.
 */
let firstSnapshot = true

const SNAPSHOT_META_FORMAT = [
  "#{pane_width}",
  "#{pane_height}",
  "#{cursor_x}",
  "#{cursor_y}",
  "#{cursor_flag}",
  "#{alternate_on}",
  "#{wrap_flag}",
  "#{mouse_standard_flag}",
  "#{mouse_button_flag}",
  "#{mouse_all_flag}",
  "#{mouse_sgr_flag}",
  "#{mouse_utf8_flag}",
  "#{keypad_cursor_flag}",
  "#{keypad_flag}",
  "#{insert_flag}",
  "#{origin_flag}",
].join(",")

function syncScreen() {
  if (closed) return
  const meta = spawnSync(
    "tmux",
    [
      ...tmuxBaseArgs,
      "display-message",
      "-p",
      "-t",
      session,
      SNAPSHOT_META_FORMAT,
    ],
    { env: tmuxEnv, encoding: "utf8", timeout: 2_000 },
  )
  if (meta.status !== 0) return
  // Keep comma-separated fields so an unavailable format variable (older tmux)
  // cannot shift the following columns.
  const fields = meta.stdout.trim().split(",")
  if (fields.length < 5 || fields.slice(0, 5).some((value) => value === "" || !Number.isFinite(Number(value)))) {
    return
  }
  const [paneWidth, paneHeight, cursorX, cursorY, cursorFlag] = fields.slice(0, 5).map(Number)
  const alternateOn = fields[5] === "1" ? 1 : 0
  const wrapFlag = fields[6] === "0" ? 0 : 1
  const flag = (index) => fields[index] === "1"
  const mouseStandard = flag(7)
  const mouseButton = flag(8)
  const mouseAll = flag(9)
  const mouseSgr = flag(10)
  const mouseUtf8 = flag(11)
  const keypadCursor = flag(12)
  const keypad = flag(13)
  const insert = flag(14)
  const origin = flag(15)
  const size = currentSize()
  if (paneWidth !== size.cols || paneHeight !== size.rows) {
    // The control client has not applied refresh-client -C yet; resend and
    // retry shortly instead of writing a snapshot at the wrong geometry.
    if (snapshotAttempts < 5) {
      snapshotAttempts += 1
      lastSize = { cols: 0, rows: 0 }
      sendSize()
      scheduleSnapshot(60)
    }
    return
  }
  snapshotAttempts = 0
  const capture = spawnSync(
    "tmux",
    [
      ...tmuxBaseArgs,
      "capture-pane",
      "-p",
      "-e",
      "-N",
      "-t",
      session,
    ],
    { env: tmuxEnv, encoding: "utf8", maxBuffer: 4 * 1024 * 1024, timeout: 2_000 },
  )
  if (capture.status !== 0) return
  const raw = capture.stdout.endsWith("\n")
    ? capture.stdout.slice(0, -1)
    : capture.stdout
  const lines = raw.split("\n").map((line) => line.replace(/\r$/, ""))
  const parts = []
  if (firstSnapshot) {
    // Control mode only forwards future %output, so a pane that entered the
    // alternate screen before this attach never sent smcup to the outer
    // terminal. Canonicalise both sides before painting the snapshot.
    parts.push("\x1b[?1049l")
    if (alternateOn === 1) parts.push("\x1b[?1049h")
  }
  // Mirror the pane's current input modes onto the outer xterm. Reset the
  // mouse tracking/encoding modes first so an application that exited (or
  // released mouse capture) between snapshots cannot leave stale tracking on.
  parts.push(
    "\x1b[?1000l",
    "\x1b[?1002l",
    "\x1b[?1003l",
    "\x1b[?1005l",
    "\x1b[?1006l",
  )
  if (mouseStandard) parts.push("\x1b[?1000h")
  if (mouseButton) parts.push("\x1b[?1002h")
  if (mouseAll) parts.push("\x1b[?1003h")
  if (mouseSgr) parts.push("\x1b[?1006h")
  else if (mouseUtf8) parts.push("\x1b[?1005h")
  parts.push(
    keypadCursor ? "\x1b[?1h" : "\x1b[?1l",
    keypad ? "\x1b=" : "\x1b>",
    // IRM is ANSI mode 4 (CSI 4 h), not a DEC private mode.
    insert ? "\x1b[4h" : "\x1b[4l",
    origin ? "\x1b[?6h" : "\x1b[?6l",
  )
  parts.push("\x1b[?7l", "\x1b[?25l")
  for (let row = 0; row < paneHeight; row += 1) {
    parts.push(
      `\x1b[${row + 1};1H\x1b[0m\x1b[2K${lines[row] ?? ""}\x1b[0m`,
    )
  }
  const cx = Math.max(0, Math.min(size.cols - 1, Math.floor(cursorX)))
  const cy = Math.max(0, Math.min(size.rows - 1, Math.floor(cursorY)))
  parts.push(`\x1b[${cy + 1};${cx + 1}H`)
  parts.push(cursorFlag === 1 ? "\x1b[?25h" : "\x1b[?25l")
  parts.push(wrapFlag === 0 ? "\x1b[?7l" : "\x1b[?7h")
  writeOut(Buffer.from(parts.join(""), "utf8"))
  firstSnapshot = false
}

let snapshotTimer = null
let snapshotAttempts = 0
function scheduleSnapshot(delay = 80) {
  if (closed) return
  if (snapshotTimer !== null) clearTimeout(snapshotTimer)
  snapshotTimer = setTimeout(() => {
    snapshotTimer = null
    syncScreen()
  }, delay)
}

process.on("SIGWINCH", () => {
  snapshotAttempts = 0
  sendSize()
  scheduleSnapshot(100)
})
process.on("SIGTERM", () => {
  restore()
  process.exit(0)
})
process.on("SIGHUP", () => {
  restore()
  process.exit(0)
})
process.on("SIGINT", () => {
  restore()
  process.exit(0)
})
stdin.on("end", () => {
  restore()
  process.exit(0)
})
stdin.on("error", () => {
  restore()
  process.exit(0)
})
// A failed attach closes tmux's stdin immediately; do not crash with EPIPE.
tmux.stdin.on("error", () => {
  restore()
})
tmux.on("error", () => {
  restore()
  process.exit(1)
})
tmux.on("close", (code) => {
  restore()
  process.exit(typeof code === "number" ? code : 0)
})

// Size the tmux window to this pty once the control client is attached. This
// also makes tmux redraw a freshly created shell's prompt into the raw stream.
sendSize()
setTimeout(() => {
  sendSize()
  scheduleSnapshot(100)
}, 50)
