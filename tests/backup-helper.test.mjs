import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const HELPER = path.join(ROOT, "workspace/backup/n8code-backup")
const hasJq = spawnSync("jq", ["--version"]).status === 0

function run(request) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "n8code-backup-"))
  // A stub restic is enough: every assertion below rejects the request before
  // restic would do any work.
  const bin = path.join(dir, "bin")
  fs.mkdirSync(bin)
  fs.writeFileSync(path.join(bin, "restic"), "#!/bin/sh\nexit 0\n", { mode: 0o755 })
  const result = spawnSync(HELPER, [], {
    input: JSON.stringify(request),
    encoding: "utf8",
    // The helper runs as root in the workspace and defaults its restic
    // cache under /var/cache; CI runners are unprivileged, so point the
    // cache at the temp dir (validation exits before restic does work).
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      RESTIC_CACHE_DIR: path.join(dir, "cache"),
    },
  })
  fs.rmSync(dir, { recursive: true, force: true })
  return result
}

function baseRequest(overrides) {
  return {
    command: "restore",
    repository: "s3:https://example.invalid/bucket",
    password: "repo-password",
    destination: { kind: "s3", config: {} },
    secret: { accessKeyId: "key", secretAccessKey: "secret" },
    snapshotId: "abcdef123456",
    include: "/home/dev/workspace/project",
    target: "/home/dev/workspace/.restore-2026-01-01",
    projectSlug: "project",
    ...overrides,
  }
}

test("backup helper refuses restore targets outside the staging folder", { skip: !hasJq }, () => {
  const traversal = run(
    baseRequest({ target: "/home/dev/workspace/.restore-../../etc" }),
  )
  assert.equal(traversal.status, 2)
  assert.match(traversal.stderr, /staging folder/)

  const nested = run(
    baseRequest({ target: "/home/dev/workspace/.restore-x/../../etc" }),
  )
  assert.equal(nested.status, 2)

  const sibling = run(baseRequest({ target: "/home/dev/workspace/project" }))
  assert.equal(sibling.status, 2)
})

test("backup helper refuses a project slug that can escape", { skip: !hasJq }, () => {
  const result = run(baseRequest({ projectSlug: ".." }))
  assert.equal(result.status, 2)
  assert.match(result.stderr, /project slug/)
})

test("backup helper refuses SFTP option injection", { skip: !hasJq }, () => {
  const result = run(
    baseRequest({
      command: "snapshots",
      repository: "sftp:backup.example:/repo",
      destination: { kind: "sftp", config: { host: "backup.example", user: "-oProxyCommand=evil" } },
      secret: { password: "secret" },
    }),
  )
  assert.equal(result.status, 2)
  assert.match(result.stderr, /SFTP user/)
})
