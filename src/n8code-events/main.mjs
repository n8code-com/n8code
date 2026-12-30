/* ------------------------------------------------------------------ */
/* Commands                                                            */
/* ------------------------------------------------------------------ */

function commandServe() {
  const shutdown = startEventServer()
  const stop = () => {
    try {
      shutdown()
    } catch {
      process.exit(0)
    }
  }
  process.on("SIGTERM", stop)
  process.on("SIGINT", stop)
  // The HTTP server and timers own the process lifetime.
  return new Promise(() => {})
}

async function commandEnsure() {
  const existing = await fetchHealth(500)
  if (existing) return { ...existing, ensured: false }
  try {
    fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 })
  } catch {
    // An unwritable state dir only disables the log file; the broker can still
    // run in memory and serve the workbench.
  }
  let stdio = "ignore"
  try {
    try {
      const stat = fs.statSync(LOG_FILE)
      if (stat.size > 512 * 1024) fs.truncateSync(LOG_FILE, 0)
    } catch {
      // No log file yet.
    }
    const fd = fs.openSync(LOG_FILE, "a", 0o600)
    stdio = ["ignore", fd, fd]
  } catch {
    stdio = "ignore"
  }
  const script = process.argv[1]
  const child = spawn(process.execPath, [script, "serve"], {
    detached: true,
    stdio,
    env: process.env,
  })
  child.unref()
  if (Array.isArray(stdio) && typeof stdio[1] === "number") {
    try {
      fs.closeSync(stdio[1])
    } catch {
      // The child owns its copy of the descriptor.
    }
  }
  const deadline = Date.now() + 5_000
  while (Date.now() < deadline) {
    await sleep(80)
    const health = await fetchHealth(500)
    if (health) return { ...health, ensured: true }
  }
  throw new Error("The workspace event broker did not start")
}

function commandStream() {
  return new Promise((resolve, reject) => {
    const request = http.request(
      {
        host: HOST,
        port: PORT,
        path: "/events",
        method: "GET",
        headers: { Accept: "text/event-stream" },
      },
      (response) => {
        if (response.statusCode !== 200) {
          reject(new Error(`Event stream failed with status ${response.statusCode}`))
          return
        }
        response.on("data", (chunk) => process.stdout.write(chunk))
        response.on("end", () => resolve(undefined))
        response.on("error", reject)
      },
    )
    const stop = () => {
      try {
        request.destroy()
      } catch {
        // Already closed.
      }
      resolve(undefined)
    }
    process.on("SIGTERM", stop)
    process.on("SIGINT", stop)
    request.on("error", reject)
    request.end()
  })
}

async function main() {
  const args = parseArgs(process.argv.slice(2))
  const command = args._[0] || "help"
  switch (command) {
    case "version":
    case "probe":
      return { ok: true, version: VERSION, port: PORT }
    case "health": {
      const health = await fetchHealth(1_000)
      if (!health) throw new Error("The workspace event broker is not running")
      return health
    }
    case "ensure":
      return await commandEnsure()
    case "stream": {
      const health = (await fetchHealth(500)) || (await commandEnsure())
      if (!health) throw new Error("The workspace event broker is not running")
      return await commandStream()
    }
    case "serve":
    case "daemon":
    case "watch":
      return await commandServe()
    default:
      return {
        ok: true,
        version: VERSION,
        usage: ["serve", "ensure", "health", "stream", "version"],
      }
  }
}

main()
  .then((result) => {
    if (result !== undefined) {
      process.stdout.write(`${JSON.stringify(result)}\n`)
    }
    process.exitCode = 0
  })
  .catch((error) => {
    process.stderr.write(
      `${JSON.stringify({
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      })}\n`,
    )
    process.exitCode = 1
  })
