#!/usr/bin/env node
/**
 * Write the get.n8code.com manifest for the current engine checkout.
 *
 * The published manifest records the engine commit it was built from, so the
 * control plane can show the real installer deploy state instead of inferring
 * it from workflow runs (Deploy All publishes without a publish.yml run).
 *
 * Usage: node scripts/write-manifest.mjs <output.json>
 */
import fs from "node:fs"
import path from "node:path"
import { execFileSync } from "node:child_process"
import { fileURLToPath } from "node:url"

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const output = process.argv[2]
if (!output) {
  console.error("Usage: node scripts/write-manifest.mjs <output.json>")
  process.exit(2)
}

const engine = execFileSync("git", ["-C", ROOT, "rev-parse", "HEAD"], {
  encoding: "utf8",
}).trim()
const source = JSON.parse(
  fs.readFileSync(path.join(ROOT, "manifest.json"), "utf8"),
)
const manifest = {
  ...source,
  engine,
  publishedAt: new Date().toISOString(),
}
fs.writeFileSync(output, `${JSON.stringify(manifest, null, 2)}\n`)
console.log(`wrote ${output} for engine ${engine}`)
