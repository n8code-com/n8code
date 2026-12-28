import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const script = fs.readFileSync(path.join(root, "scripts/swap-setup.sh"), "utf8")

test("swap setup owns one shared host swapfile and never a workspace swap", () => {
  assert.match(script, /MAIN_SWAPFILE="\/swapfile\.n8code"/)
  assert.match(script, /legacy_swapfiles\(\)/)
  assert.match(script, /safe_swapoff\(\)/)
  assert.match(script, /N8CODE_ZRAM=/)
  assert.doesNotMatch(script, /n8code-ws-/)
  assert.doesNotMatch(script, /\/home\/dev\/.*swap/i)
})

test("swap setup installs a persistent zram tier with a higher swap priority", () => {
  assert.match(script, /n8code-zram\.service/)
  assert.match(script, /\/etc\/modules-load\.d\/n8code-zram\.conf/)
  assert.match(script, /swapon -p 100 "\$DEV"/)
  assert.match(script, /for algo in zstd lz4 lzo/)
  assert.match(script, /N8CODE_SWAP_GB=0/)
})

test("installer and CLI accept --swap-gb and record the effective host facts", () => {
  const installer = fs.readFileSync(path.join(root, "install-host.sh"), "utf8")
  const cli = fs.readFileSync(path.join(root, "n8code"), "utf8")
  assert.match(installer, /--swap-gb\) SWAP_GB="\$2"/)
  assert.match(installer, /host_env_line N8CODE_SWAP_GB "\$SWAP_EFFECTIVE_GB"/)
  assert.match(installer, /host_env_line N8CODE_ZRAM "\$SWAP_ZRAM"/)
  assert.match(cli, /--swap-gb\) swap_gb_arg=/)
  assert.match(cli, /installer_args\+=\(--swap-gb "\$swap_gb"\)/)
  assert.match(cli, /--swap-gb \*/)
  assert.doesNotMatch(cli, /--features \* --swap-gb \*/)
})
