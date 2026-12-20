#!/usr/bin/env node
/**
 * N8code workspace event broker.
 *
 * Runs inside the workspace as the `dev` user. One broker per workspace
 * watches the workspace tree (including project `.git` directories) and serves
 * batched Server-Sent Events on loopback HTTP. Desktop reaches it over an SSH
 * direct-tcpip forward; the browser workbench goes through the control plane's
 * `/api/workspaces/:id/events` relay.
 *
 * Commands are line-oriented and print one JSON object on stdout:
 *   version, health, ensure, serve, watch, stream
 */
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import http from "node:http"
import crypto from "node:crypto"
import { spawn } from "node:child_process"

const VERSION = "1.0.0"
const WORKSPACE_ROOT = path.resolve(
  process.env.N8CODE_WORKSPACE_ROOT || path.join(os.homedir(), "workspace"),
)
const STATE_DIR = path.resolve(
  process.env.N8CODE_EVENTS_STATE_DIR || path.join(os.homedir(), ".n8code"),
)
const LOG_FILE = path.join(STATE_DIR, "events.log")
const HOST = "127.0.0.1"
const PORT = parsePort(process.env.N8CODE_EVENTS_PORT, 47831)
// Batch window: fs.watch emits several events for one save (temp file, rename,
// write). 120 ms coalesces them without feeling laggy.
const BATCH_MS = 120
const MAX_BATCH_CHANGES = 400
const MAX_WALK_FILES = 20_000
const POLL_MS = 15_000
const KEEPALIVE_MS = 15_000
// Stop shortly after the last workbench closes so idle RAM returns to zero.
const IDLE_SHUTDOWN_MS = parseDuration(
  process.env.N8CODE_EVENTS_IDLE_MS,
  30_000,
  5_000,
)
const MAX_SSE_BUFFER = 1_000_000
const METRICS_INTERVAL_MS = parseDuration(
  process.env.N8CODE_EVENTS_METRICS_MS,
  1_500,
  250,
)
const FIRST_METRICS_DELAY_MS = Math.min(300, METRICS_INTERVAL_MS)
