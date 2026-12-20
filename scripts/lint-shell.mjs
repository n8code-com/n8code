#!/usr/bin/env node
/**
 * Lint every shell file in the engine checkout.
 *
 * 1. `bash -n` syntax-checks every shell file (sources, generated
 *    artifacts, scripts, workspace helpers, container entrypoints).
 * 2. ShellCheck runs at its default severity over every runnable shell file
 *    with the full diagnostic set (errors, warnings and notes/style).
 *
 * Shell fragments under `src/` are concatenated into the generated artifacts
 * (`install-host.sh`, `n8code`, `scripts/workspace-inplace.sh`,
 * `scripts/workspace-bundles.sh`) by `scripts/build-standalone.sh`, so they
 * are linted through those artifacts instead of in isolation. Every other
 * shell file is linted directly; container entrypoints and config scripts such
 * as `workspace/backup/n8code-backup`, `workspace/config/xstartup` and
 * `workspace/deploy/n8code-deploy` are detected by shebang as well as by
 * `.sh` extension.
 *
 * ShellCheck is resolved from PATH first (CI installs the distro package),
 * then from the `shellcheck` npm devDependency, whose wrapper downloads the
 * matching binary on first use (including on Windows).
 */
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const SKIP_DIRS = new Set([".git", "node_modules"])

function walk(dir, files = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (SKIP_DIRS.has(entry.name)) continue
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) walk(full, files)
    else files.push(full)
  }
  return files
}

function hasShellShebang(file) {
  let fd
  try {
    fd = fs.openSync(file, "r")
    const buffer = Buffer.alloc(128)
    const read = fs.readSync(fd, buffer, 0, buffer.length, 0)
    const firstLine = buffer.subarray(0, read).toString("utf8").split(/\r?\n/, 1)[0]
    return (
      /^#!.*\/(?:bash|sh|dash)\b/.test(firstLine) ||
      /^#!.*\/env\s+(?:-S\s+)?(?:bash|sh|dash)\b/.test(firstLine)
    )
  } catch {
    return false
  } finally {
    if (fd !== undefined) fs.closeSync(fd)
  }
}

function isShellFile(file) {
  const name = path.basename(file)
  if (name === "n8code" || name === "n8code-backup") return true
  if (file.endsWith(".sh")) return true
  return hasShellShebang(file)
}

const relative = (file) => path.relative(ROOT, file).split(path.sep).join("/")
const shellFiles = walk(ROOT)
  .filter(isShellFile)
  .map((file) => ({ full: file, rel: relative(file) }))
  .sort((a, b) => a.rel.localeCompare(b.rel))

const shellcheckTargets = shellFiles.filter(({ rel }) => !rel.startsWith("src/")).map(({ rel }) => rel)

function findShellcheck() {
  const onPath = spawnSync("shellcheck", ["--version"], { stdio: "ignore" })
  if (onPath.status === 0) return { command: "shellcheck", prefix: [] }
  const local = path.join(ROOT, "node_modules", "shellcheck", "bin", "shellcheck.js")
  if (fs.existsSync(local)) return { command: process.execPath, prefix: [local] }
  return null
}

function run(command, args, options = {}) {
  const result = spawnSync(command, args, { stdio: "inherit", cwd: ROOT, ...options })
  return result.status === 0
}

let failed = false

// 1. Syntax: every shell file, no exceptions.
for (const { rel } of shellFiles) {
  if (!run("bash", ["-n", rel])) {
    console.error(`bash -n failed: ${rel}`)
    failed = true
  }
}

// 2. ShellCheck: full default diagnostic set over every runnable shell file.
const shellcheck = findShellcheck()
if (!shellcheck) {
  console.error(
    "ShellCheck not found. Run `npm install` in the repository root, or install ShellCheck yourself.",
  )
  failed = true
} else {
  const args = [...shellcheck.prefix, ...shellcheckTargets]
  if (!run(shellcheck.command, args)) {
    console.error("ShellCheck reported findings.")
    failed = true
  }
}

if (failed) process.exit(1)
console.log(
  `Shell lint passed: ${shellFiles.length} files syntax-checked, ${shellcheckTargets.length} ShellCheck targets (default severity).`,
)
