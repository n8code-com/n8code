#!/usr/bin/env node
/**
 * N8code local file history.
 *
 * Runs inside the workspace. Both the Electron main process and the browser
 * API call this helper over SSH, so every client sees the same versions.
 * Snapshots live under `~/.n8code/history`, outside the project folders, and
 * never touch Git.
 *
 * Commands are line-oriented and return one JSON object on stdout:
 *   version, save, delete, rename, list, recent, diff, restore, forget, clear,
 *   config, config-set, record, watch
 */
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import crypto from "node:crypto"

const VERSION = "1.0.0"
const WORKSPACE_ROOT = path.resolve(
  process.env.N8CODE_WORKSPACE_ROOT || path.join(os.homedir(), "workspace"),
)
const HISTORY_ROOT = path.resolve(
  process.env.N8CODE_HISTORY_ROOT || path.join(os.homedir(), ".n8code", "history"),
)
const FILES_DIR = path.join(HISTORY_ROOT, "files")
const CONFIG_FILE = path.join(HISTORY_ROOT, "config.json")
const PRUNE_MARKER = path.join(HISTORY_ROOT, ".prune")
const SAVE_LOCK = path.join(HISTORY_ROOT, ".save-lock")
const MAX_WALK_FILES = 20_000
const MAX_DELETE_TREE_FILES = 2_000
const MAX_DIFF_BYTES = 1_500_000

const DEFAULT_CONFIG = {
  enabled: true,
  watch: true,
  maxEntries: 50,
  retentionDays: 30,
  maxWorkspaceMb: 512,
  maxFileKb: 2048,
  mergeWindowSeconds: 5,
  watchExclude: [
    ".git",
    ".n8code",
    "node_modules",
    "dist",
    "build",
    ".next",
    "target",
    "vendor",
    ".venv",
    "venv",
    "__pycache__",
    "coverage",
    ".cache",
    ".turbo",
    ".parcel-cache",
  ],
}

const SOURCES = new Set(["editor", "explorer", "replace", "watch", "restore", "system"])
const KINDS = new Set(["save", "before", "delete", "rename", "restore", "external"])

