import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const bakeScript = path.join(root, "scripts/workspace-windows-bake.sh")
const runtimeScript = path.join(root, "scripts/workspace-windows.sh")

function renderAnswer(extraEnv = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "n8code-windows-answer-"))
  fs.chmodSync(dir, 0o777)
  const result = spawnSync(
    "bash",
    [bakeScript, "--render-answer", dir],
    {
      encoding: "utf8",
      env: {
        ...process.env,
        N8CODE_WINDOWS_PASSWORD: "TestPass1234",
        ...extraEnv,
      },
    },
  )
  assert.equal(result.status, 0, result.stderr || result.stdout)
  return {
    dir,
    xml: fs.readFileSync(path.join(dir, "autounattend.xml"), "utf8"),
    ps: fs.readFileSync(path.join(dir, "bootstrap.ps1"), "utf8"),
  }
}

test("windows bake renders a well-formed unattended answer with autologon and RDP", () => {
  const { dir, xml, ps } = renderAnswer()
  const parse = spawnSync(
    "python3",
    [
      "-c",
      "import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])",
      path.join(dir, "autounattend.xml"),
    ],
    { encoding: "utf8" },
  )
  assert.equal(parse.status, 0, parse.stderr || "autounattend.xml is not well-formed")

  assert.match(xml, /<AutoLogon>/)
  assert.match(xml, /<Username>Administrator<\/Username>/)
  assert.match(xml, /<LogonCount>999<\/LogonCount>/)
  assert.match(xml, /<Value>TestPass1234<\/Value>/)
  assert.match(xml, /Windows Server 2022 SERVERSTANDARD/)
  assert.match(xml, /<FirstLogonCommands>/)
  assert.match(xml, /bootstrap\.ps1/)
  assert.match(xml, /<Path>D:\\amd64\\w10<\/Path>/)

  assert.doesNotMatch(xml, /@[A-Z_]+@/)
  assert.doesNotMatch(ps, /@[A-Z_]+@/)
  assert.match(ps, /\$password = 'TestPass1234'/)
  assert.match(ps, /AutoAdminLogon/)
  assert.match(ps, /fDenyTSConnections' -Value 0/)
  assert.match(ps, /UserAuthentication' -Value 0/)
  assert.match(ps, /N8code RDP/)
  assert.match(ps, /pnputil\.exe \/add-driver/)
  assert.match(ps, /qemu-ga-x86_64\.msi/)
  assert.match(ps, /EnableLUA' -Value 0/)
  assert.match(ps, /N8CODE_WINDOWS_READY/)
  assert.match(ps, /Bootstrap complete; waiting for the host RDP-ready check/)
  assert.match(ps, /NetKVM\\w10\\amd64/)
})

test("windows bake includes an optional product key and escapes template XML", () => {
  const withKey = renderAnswer({ N8CODE_WINDOWS_PRODUCT_KEY: "XXXXX-YYYYY-ZZZZZ" })
  assert.match(withKey.xml, /<ProductKey>/)
  assert.match(withKey.xml, /XXXXX-YYYYY-ZZZZZ/)

  const withoutKey = renderAnswer({ N8CODE_WINDOWS_IMAGE_NAME: "Windows Server 2025 SERVERSTANDARD" })
  assert.doesNotMatch(withoutKey.xml, /<ProductKey>/)
  assert.match(withoutKey.xml, /Windows Server 2025 SERVERSTANDARD/)

  const escaped = renderAnswer({ N8CODE_WINDOWS_PASSWORD: "A&B<C>'D" })
  const parse = spawnSync(
    "python3",
    [
      "-c",
      "import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])",
      path.join(escaped.dir, "autounattend.xml"),
    ],
    { encoding: "utf8" },
  )
  assert.equal(parse.status, 0, parse.stderr || "escaped autounattend.xml is not well-formed")
  assert.match(escaped.ps, /\$password = 'A&B<C>''D'/)
})

test("windows runtime reports JSON status and refuses start without an image", () => {
  const stateDir = fs.mkdtempSync(path.join(os.tmpdir(), "n8code-windows-state-"))
  fs.chmodSync(stateDir, 0o777)
  const env = { ...process.env, N8CODE_WINDOWS_DIR: stateDir }

  const status = spawnSync("bash", [runtimeScript, "status"], {
    encoding: "utf8",
    env,
  })
  assert.equal(status.status ?? 0, 0, status.stderr)
  const parsed = JSON.parse(status.stdout.trim())
  assert.equal(parsed.available, true)
  assert.equal(parsed.image, false)
  assert.equal(parsed.running, false)
  assert.equal(parsed.rdpHost, "127.0.0.1")
  assert.equal(parsed.rdpPort, 13389)
  assert.equal(parsed.rdpUser, "Administrator")
  assert.equal(parsed.rdpPassword, null)

  const start = spawnSync("bash", [runtimeScript, "start"], {
    encoding: "utf8",
    env,
  })
  assert.equal(start.status, 3)
  const startJson = JSON.parse(start.stdout.trim())
  assert.equal(startJson.ok, false)
  assert.equal(startJson.error, "not_installed")
})

test("windows bake and runtime scripts encode the KVM + RDP contract", () => {
  const bake = fs.readFileSync(bakeScript, "utf8")
  const runtime = fs.readFileSync(runtimeScript, "utf8")
  assert.match(bake, /-machine "pc,accel=kvm"/)
  assert.match(bake, /virtio-scsi-pci/)
  assert.match(bake, /virtio-net-pci/)
  assert.match(bake, /-serial "file:\$SERIAL_LOG"/)
  assert.match(bake, /rdp_responds/)
  assert.match(bake, /hostfwd=tcp:127\.0\.0\.1:\$\{BAKE_RDP_PORT\}-:3389/)
  assert.match(bake, /system_powerdown/)
  assert.match(bake, /genisoimage -quiet -J -R -V N8CODE_ANS/)
  assert.match(bake, /chmod 0444 "\$PARTIAL_IMAGE"/)

  assert.match(runtime, /hostfwd=tcp:127\.0\.0\.1:\$\{RDP_PORT\}-:3389/)
  assert.match(runtime, /qemu-img|QEMU_IMG/)
  assert.match(runtime, /-F qcow2 -b "\$BASE_IMAGE" "\$OVERLAY_IMAGE"/)
  assert.match(runtime, /system_powerdown/)
  assert.match(runtime, /run_qemu "\$qemu_path"/)
  assert.match(runtime, /cmd_view\(\)/)
  assert.match(runtime, /kasmvncserver/)
  assert.match(runtime, /xfreerdp/)
  assert.match(runtime, /panelReady/)
  assert.match(bake, /freerdp2-x11/)
  assert.match(bake, /ensure_kasmvnc/)
  assert.match(bake, /kasmvncserver_ubuntu_noble_1\.5\.2_amd64\.deb/)
})
