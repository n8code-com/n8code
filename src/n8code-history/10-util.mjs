function parseArgs(argv) {
  const result = { _: [] }
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]
    if (!arg) continue
    if (arg.startsWith("--")) {
      const equals = arg.indexOf("=")
      if (equals !== -1) {
        result[arg.slice(2, equals)] = arg.slice(equals + 1)
        continue
      }
      const key = arg.slice(2)
      const next = argv[index + 1]
      if (next === undefined || next.startsWith("--")) {
        result[key] = true
      } else {
        result[key] = next
        index += 1
      }
      continue
    }
    result._.push(arg)
  }
  return result
}

function log(message) {
  process.stdout.write(`[n8code-history] ${message}\n`)
}

function logError(error) {
  const message = error instanceof Error ? error.message : String(error)
  process.stderr.write(`[n8code-history] ${message}\n`)
}

function ensureDir(directory, mode = 0o700) {
  const existed = pathExists(directory)
  fs.mkdirSync(directory, { recursive: true, mode })
  if (!existed) {
    try {
      fs.chmodSync(directory, mode)
    } catch {
      // Best effort on filesystems that do not implement POSIX modes.
    }
  }
}

function writeFileAtomic(file, data, mode = 0o600) {
  ensureDir(path.dirname(file), 0o700)
  const tmp = path.join(
    path.dirname(file),
    `.n8code-tmp-${process.pid}-${crypto.randomBytes(6).toString("hex")}`,
  )
  try {
    fs.writeFileSync(tmp, data, { mode })
    try {
      fs.chmodSync(tmp, mode)
    } catch {
      // Best effort.
    }
    fs.renameSync(tmp, file)
  } finally {
    try {
      fs.unlinkSync(tmp)
    } catch {
      // The rename consumed it.
    }
  }
}

function writeJsonAtomic(file, value) {
  writeFileAtomic(file, `${JSON.stringify(value)}\n`, 0o600)
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, "utf8"))
  } catch {
    return null
  }
}

function sha256(value) {
  return crypto.createHash("sha256").update(value).digest("hex")
}

function lstatOrNull(abs) {
  try {
    return fs.lstatSync(abs)
  } catch (error) {
    if (error && error.code === "ENOENT") return null
    throw error
  }
}

function clampInt(value, min, max, fallback) {
  const parsed = Number(value)
  if (!Number.isFinite(parsed)) return fallback
  return Math.min(max, Math.max(min, Math.round(parsed)))
}

