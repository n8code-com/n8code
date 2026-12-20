/* ------------------------------------------------------------------ */
/* Utilities                                                           */
/* ------------------------------------------------------------------ */

function parsePort(value, fallback) {
  const parsed = Number(value)
  if (!Number.isInteger(parsed) || parsed < 1 || parsed > 65535) return fallback
  return parsed
}

function parseDuration(value, fallback, min) {
  const parsed = Number(value)
  if (!Number.isFinite(parsed)) return fallback
  return Math.max(min, Math.round(parsed))
}

function log(message) {
  process.stdout.write(`[n8code-events] ${message}\n`)
}

function logError(error) {
  const message = error instanceof Error ? error.message : String(error)
  process.stderr.write(`[n8code-events] ${message}\n`)
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function parseArgs(argv) {
  const result = { _: [] }
  for (const arg of argv) {
    if (!arg) continue
    if (arg.startsWith("--")) {
      result[arg.slice(2)] = true
    } else {
      result._.push(arg)
    }
  }
  return result
}

/** GET a JSON document from the broker; resolves null on any failure. */
function requestBroker(pathname, timeoutMs = 800, method = "GET") {
  return new Promise((resolve) => {
    let settled = false
    const finish = (value) => {
      if (settled) return
      settled = true
      resolve(value)
    }
    let request
    try {
      request = http.request(
        {
          host: HOST,
          port: PORT,
          path: pathname,
          method,
          timeout: timeoutMs,
        },
        (response) => {
          let body = ""
          response.setEncoding("utf8")
          response.on("data", (chunk) => {
            body += chunk
            if (body.length > MAX_SSE_BUFFER) {
              request.destroy()
              finish(null)
            }
          })
          response.on("end", () => {
            if (response.statusCode !== 200) {
              finish(null)
              return
            }
            try {
              finish(JSON.parse(body))
            } catch {
              finish(null)
            }
          })
          response.on("error", () => finish(null))
        },
      )
    } catch {
      finish(null)
      return
    }
    request.on("timeout", () => {
      request.destroy()
      finish(null)
    })
    request.on("error", () => finish(null))
    request.end()
  })
}

function fetchHealth(timeoutMs = 800) {
  return requestBroker("/health", timeoutMs)
}
