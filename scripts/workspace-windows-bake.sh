#!/usr/bin/env bash
# Bake a ready-to-use Windows Server KVM image for an N8code workspace.
#
# Runs inside a workspace with:
#   - root (installs QEMU/genisoimage via apt-get when missing)
#   - /dev/kvm (nested virtualization on the host)
#   - ~25 GB free in the workspace home volume
#   - a Windows x64 ISO (N8CODE_WINDOWS_ISO=/path/win.iso or https:// URL)
#
# Output:
#   /home/dev/.n8code/windows/windows-base.qcow2   read-only base image
#   /home/dev/.n8code/windows/image.json           non-secret metadata
#   /home/dev/.n8code/windows/credentials.json     Administrator password (0600)
#
# The image is installed unattended: Windows Server (default 2022 Standard) is
# installed on a virtio-scsi disk with virtio-net, the Administrator account
# logs on automatically, RDP is enabled, UAC/sleep/auto-restart are disabled,
# virtio drivers and the QEMU guest agent are installed. Readiness is detected
# by probing RDP through QEMU hostfwd, then the baker powers the VM down.
set -euo pipefail

WINDOWS_DIR="${N8CODE_WINDOWS_DIR:-/home/dev/.n8code/windows}"
BASE_IMAGE="${N8CODE_WINDOWS_BASE_IMAGE:-$WINDOWS_DIR/windows-base.qcow2}"
ISO_ARG="${N8CODE_WINDOWS_ISO:-}"
IMAGE_NAME="${N8CODE_WINDOWS_IMAGE_NAME:-Windows Server 2022 SERVERSTANDARD}"
PRODUCT_KEY="${N8CODE_WINDOWS_PRODUCT_KEY:-}"
HOSTNAME_VALUE="${N8CODE_WINDOWS_HOSTNAME:-N8CODE-WIN}"
PASSWORD="${N8CODE_WINDOWS_PASSWORD:-}"
DISK_GB="${N8CODE_WINDOWS_DISK_GB:-64}"
RAM_MB="${N8CODE_WINDOWS_BAKE_RAM_MB:-3072}"
CPUS="${N8CODE_WINDOWS_BAKE_CPUS:-2}"
TIMEOUT="${N8CODE_WINDOWS_BAKE_TIMEOUT:-7200}"
MIN_FREE_GB="${N8CODE_WINDOWS_MIN_FREE_GB:-20}"
VIRTIO_ISO_ARG="${N8CODE_VIRTIO_ISO:-}"
VIRTIO_URL="${N8CODE_VIRTIO_ISO_URL:-https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso}"
RENDER_DIR=""
DEPS_ONLY=0
BAKE_RDP_PORT="${N8CODE_WINDOWS_BAKE_RDP_PORT:-13390}"

log() { printf '\n\033[1;34m[n8code-windows]\033[0m %s\n' "$*" >&2; }
warn() { printf '\n\033[1;33m[n8code-windows]\033[0m %s\n' "$*" >&2; }
die() { printf '[n8code-windows] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
usage: n8code-windows-bake [--render-answer DIR] [--deps-only] [--help]

environment:
  N8CODE_WINDOWS_ISO          Windows x64 ISO path or https URL (required)
  N8CODE_WINDOWS_IMAGE_NAME   /IMAGE/NAME value (default Windows Server 2022 SERVERSTANDARD)
  N8CODE_WINDOWS_PRODUCT_KEY  optional product key
  N8CODE_WINDOWS_DISK_GB      qcow2 virtual disk size (default 64)
  N8CODE_WINDOWS_BAKE_RAM_MB  installer VM RAM in MiB (default 3072)
  N8CODE_WINDOWS_BAKE_CPUS    installer VM vCPUs (default 2)
  N8CODE_WINDOWS_PASSWORD     Administrator password (random when omitted)
  N8CODE_WINDOWS_BAKE_TIMEOUT install timeout seconds (default 7200)
  N8CODE_WINDOWS_MIN_FREE_GB  required free disk before starting (default 20)
  N8CODE_WINDOWS_HOSTNAME     Windows computer name (default N8CODE-WIN)
  N8CODE_VIRTIO_ISO           virtio-win ISO path or URL
  N8CODE_VIRTIO_ISO_URL       virtio-win ISO URL to download

  --render-answer DIR   write autounattend.xml + bootstrap.ps1 to DIR and exit
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --render-answer)
      [ $# -ge 2 ] || die "--render-answer needs a directory"
      RENDER_DIR="$2"
      shift 2
      ;;
    --deps-only)
      DEPS_ONLY=1
      shift
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

is_uint() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
  esac
}

for pair in "DISK_GB:$DISK_GB" "RAM_MB:$RAM_MB" "CPUS:$CPUS" \
  "TIMEOUT:$TIMEOUT" "MIN_FREE_GB:$MIN_FREE_GB"; do
  name="${pair%%:*}"
  value="${pair#*:}"
  is_uint "$value" || die "$name must be a positive integer (got '$value')"
  [ "$value" -gt 0 ] || die "$name must be greater than zero"
done

if [ "${#HOSTNAME_VALUE}" -gt 15 ]; then
  HOSTNAME_VALUE="${HOSTNAME_VALUE:0:15}"
fi

generate_password() {
  (set +o pipefail; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)
}

if [ -z "$PASSWORD" ]; then
  PASSWORD="$(generate_password)"
fi
[ -n "$PASSWORD" ] || die "could not generate an Administrator password"

render_answer() {
  local dir="$1"
  mkdir -p "$dir"
  cat >"$dir/bootstrap.ps1" <<'PS'
# N8code Windows guest bootstrap. Runs once at the first Administrator logon.
$ErrorActionPreference = 'Continue'
$logDir = 'C:\n8code'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir 'bootstrap.log'
$readyFile = Join-Path $logDir 'ready.json'
$password = '@PASSWORD_PS@'

function Write-Log {
  param([string]$Message)
  $line = '{0} {1}' -f (Get-Date -Format 'o'), $Message
  Add-Content -Path $logFile -Value $line -ErrorAction SilentlyContinue
}

function Write-Serial {
  param([string]$Message)
  try {
    $port = New-Object System.IO.Ports.SerialPort 'COM1', 115200, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One
    $port.Open()
    $port.WriteLine($Message)
    $port.Close()
  } catch { }
}

function Find-DriveFile {
  param([string]$RelativePath)
  foreach ($drive in (Get-PSDrive -PSProvider FileSystem)) {
    if (-not $drive.Root) { continue }
    $candidate = Join-Path $drive.Root $RelativePath
    if (Test-Path -LiteralPath $candidate) { return $candidate }
  }
  return $null
}

if (Test-Path -LiteralPath $readyFile) {
  Write-Serial 'N8CODE_WINDOWS_READY'
  exit 0
}

Write-Serial 'N8CODE_WINDOWS_BOOTSTRAP'
Write-Log 'N8code Windows bootstrap started'

# Virtio drivers: storage was loaded by Setup; install the remaining classes
# (NetKVM, vioserial, balloon, ...) so networking and the guest agent work.
$virtioRoot = $null
foreach ($drive in (Get-PSDrive -PSProvider FileSystem)) {
  if (-not $drive.Root) { continue }
  if (Test-Path -LiteralPath (Join-Path $drive.Root 'NetKVM\w10\amd64')) {
    $virtioRoot = $drive.Root
    break
  }
  if (-not $virtioRoot -and (Test-Path -LiteralPath (Join-Path $drive.Root 'amd64\w10\viostor.inf'))) {
    $virtioRoot = $drive.Root
  }
}
if ($virtioRoot) {
  Write-Log "Installing virtio drivers from $virtioRoot"
  Write-Serial 'N8CODE_WINDOWS_STEP drivers'
  foreach ($rel in @(
    'amd64\w10',
    'NetKVM\w10\amd64',
    'Balloon\w10\amd64',
    'vioserial\w10\amd64',
    'viosock\w10\amd64',
    'vioinput\w10\amd64',
    'viogpudo\w10\amd64',
    'qemufwcfg\w10\amd64'
  )) {
    $dir = Join-Path $virtioRoot $rel
    if (Test-Path -LiteralPath $dir) {
      & pnputil.exe /add-driver (Join-Path $dir '*.inf') /install 2>&1 |
        Out-File -FilePath $logFile -Append -Encoding utf8
    }
  }
} else {
  Write-Log 'virtio-win ISO not found; skipping extra driver install'
}

# QEMU guest agent for graceful shutdown and future host <-> guest control.
$qgaMsi = Find-DriveFile 'guest-agent\qemu-ga-x86_64.msi'
if ($qgaMsi) {
  Write-Log "Installing QEMU guest agent from $qgaMsi"
  Write-Serial 'N8CODE_WINDOWS_STEP guest-agent'
  Start-Process -FilePath 'msiexec.exe' -Wait -ArgumentList @('/i', ('"' + $qgaMsi + '"'), '/qn', '/norestart')
  Set-Service -Name 'QEMU-GA' -StartupType Automatic -ErrorAction SilentlyContinue
  Start-Service -Name 'QEMU-GA' -ErrorAction SilentlyContinue
} else {
  Write-Log 'QEMU guest agent MSI not found; skipping'
}

# Persistent Administrator auto-logon (survives reboots of the baked disk).
$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Set-ItemProperty -Path $winlogon -Name 'AutoAdminLogon' -Value '1' -Type String
Set-ItemProperty -Path $winlogon -Name 'DefaultUserName' -Value 'Administrator' -Type String
Set-ItemProperty -Path $winlogon -Name 'DefaultDomainName' -Value $env:COMPUTERNAME -Type String
Set-ItemProperty -Path $winlogon -Name 'DefaultPassword' -Value $password -Type String
Remove-ItemProperty -Path $winlogon -Name 'AutoLogonCount' -ErrorAction SilentlyContinue

# RDP enabled, firewall open, NLA off for gateway compatibility.
$ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
Set-ItemProperty -Path $ts -Name 'fDenyTSConnections' -Value 0 -Type DWord
$rdpTcp = Join-Path $ts 'WinStations\RDP-Tcp'
Set-ItemProperty -Path $rdpTcp -Name 'UserAuthentication' -Value 0 -Type DWord
Set-Service -Name 'TermService' -StartupType Automatic -ErrorAction SilentlyContinue
Restart-Service -Name 'TermService' -Force -ErrorAction SilentlyContinue
try {
  New-NetFirewallRule -DisplayName 'N8code RDP' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -ErrorAction Stop | Out-Null
} catch { }
Write-Serial 'N8CODE_WINDOWS_STEP rdp'
Write-Log 'RDP enabled on TCP 3389'

# UAC off so Administrator works without consent prompts (effective next boot).
$policies = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
Set-ItemProperty -Path $policies -Name 'EnableLUA' -Value 0 -Type DWord
Set-ItemProperty -Path $policies -Name 'ConsentPromptBehaviorAdmin' -Value 0 -Type DWord
Set-ItemProperty -Path $policies -Name 'PromptOnSecureDesktop' -Value 0 -Type DWord

# Headless VM: never sleep, never turn the display off, no hibernation file.
& powercfg.exe /change standby-timeout-ac 0 | Out-Null
& powercfg.exe /change monitor-timeout-ac 0 | Out-Null
& powercfg.exe /change hibernate-timeout-ac 0 | Out-Null
& powercfg.exe /hibernate off | Out-Null
Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name 'ScreenSaveActive' -Value '0' -ErrorAction SilentlyContinue

# Chromium/toolchain friendly defaults.
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name 'LongPathsEnabled' -Value 1 -Type DWord
New-Item -ItemType Directory -Force -Path 'C:\Users\Administrator\workspace' | Out-Null
try {
  Add-MpPreference -ExclusionPath 'C:\Users\Administrator\workspace', 'C:\n8code' -ErrorAction Stop
} catch { }

# Keep workspaces stable: no automatic Windows Update reboots.
$updateKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
New-Item -Path $updateKey -Force | Out-Null
Set-ItemProperty -Path $updateKey -Name 'NoAutoUpdate' -Value 1 -Type DWord
Set-ItemProperty -Path $updateKey -Name 'NoAutoRebootWithLoggedOnUsers' -Value 1 -Type DWord

# Server Manager should not open at every logon.
Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\ServerManager' -Name 'DoNotOpenServerManagerAtLogon' -Value 1 -Type DWord -ErrorAction SilentlyContinue

$ready = @{
  ready = $true
  user = 'Administrator'
  image = '@IMAGE_NAME_PS@'
  hostname = $env:COMPUTERNAME
  completedAt = (Get-Date).ToUniversalTime().ToString('o')
} | ConvertTo-Json -Compress
[System.IO.File]::WriteAllText($readyFile, $ready)

# Stay running: the host polls the forwarded RDP port, then powers the VM
# down cleanly and finalizes the image.
Write-Log 'Bootstrap complete; waiting for the host RDP-ready check'
Write-Serial 'N8CODE_WINDOWS_READY'
PS
  cat >"$dir/autounattend.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <SetupUILanguage>
        <UILanguage>en-US</UILanguage>
      </SetupUILanguage>
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <DriverPaths>
        <PathAndCredentials wcm:action="add" wcm:keyValue="1"><Path>D:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="2"><Path>D:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="3"><Path>D:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="4"><Path>E:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="5"><Path>E:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="6"><Path>E:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="7"><Path>F:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="8"><Path>F:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="9"><Path>F:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="10"><Path>G:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="11"><Path>G:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="12"><Path>G:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="13"><Path>H:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="14"><Path>H:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="15"><Path>H:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="16"><Path>I:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="17"><Path>I:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="18"><Path>I:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="19"><Path>J:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="20"><Path>J:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="21"><Path>J:\vioserial\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="22"><Path>K:\amd64\w10</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="23"><Path>K:\NetKVM\w10\amd64</Path></PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="24"><Path>K:\vioserial\w10\amd64</Path></PathAndCredentials>
      </DriverPaths>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <DiskConfiguration>
        <Disk wcm:action="add">
          <DiskID>0</DiskID>
          <WillWipeDisk>true</WillWipeDisk>
          <CreatePartitions>
            <CreatePartition wcm:action="add">
              <Order>1</Order>
              <Type>Primary</Type>
              <Extend>true</Extend>
            </CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Order>1</Order>
              <PartitionID>1</PartitionID>
              <Label>Windows</Label>
              <Format>NTFS</Format>
              <Letter>C</Letter>
              <Active>true</Active>
            </ModifyPartition>
          </ModifyPartitions>
        </Disk>
        <WillShowUI>OnError</WillShowUI>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/NAME</Key>
              <Value>@IMAGE_NAME_XML@</Value>
            </MetaData>
          </InstallFrom>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>1</PartitionID>
          </InstallTo>
          <WillShowUI>OnError</WillShowUI>
        </OSImage>
      </ImageInstall>
      <UserData>
        <AcceptEula>true</AcceptEula>
        <FullName>N8code</FullName>
        <Organization>N8code</Organization>
        <!--N8CODE_PRODUCT_KEY-->
      </UserData>
      <EnableFirewall>true</EnableFirewall>
      <DynamicUpdate>
        <Enable>false</Enable>
      </DynamicUpdate>
    </component>
  </settings>
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <ComputerName>@HOSTNAME_XML@</ComputerName>
      <TimeZone>UTC</TimeZone>
      <RegisteredOwner>N8code</RegisteredOwner>
      <RegisteredOrganization>N8code</RegisteredOrganization>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <UserAccounts>
        <AdministratorPassword>
          <Value>@PASSWORD_XML@</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
      <AutoLogon>
        <Password>
          <Value>@PASSWORD_XML@</Value>
          <PlainText>true</PlainText>
        </Password>
        <Enabled>true</Enabled>
        <LogonCount>999</LogonCount>
        <Username>Administrator</Username>
      </AutoLogon>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <NetworkLocation>Work</NetworkLocation>
        <ProtectYourPC>3</ProtectYourPC>
        <SkipMachineOOBE>true</SkipMachineOOBE>
        <SkipUserOOBE>true</SkipUserOOBE>
      </OOBE>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <CommandLine>cmd /c for %i in (D E F G H I J K) do @if exist %i:\bootstrap.ps1 powershell -NoProfile -ExecutionPolicy Bypass -File %i:\bootstrap.ps1</CommandLine>
          <Description>N8code Windows bootstrap</Description>
          <RequiresUserInput>false</RequiresUserInput>
        </SynchronousCommand>
      </FirstLogonCommands>
      <RegisteredOwner>N8code</RegisteredOwner>
      <RegisteredOrganization>N8code</RegisteredOrganization>
    </component>
  </settings>
</unattend>
XML
  python3 - "$dir" "$PASSWORD" "$IMAGE_NAME" "$HOSTNAME_VALUE" "$PRODUCT_KEY" <<'PY'
import pathlib
import sys
import xml.sax.saxutils as sax

answer_dir = pathlib.Path(sys.argv[1])
password = sys.argv[2]
image_name = sys.argv[3]
hostname = sys.argv[4]
product_key = sys.argv[5].strip()


def xml_escape(value: str) -> str:
    return sax.escape(value, {'"': "&quot;", "'": "&apos;"})


ps_path = pathlib.Path(answer_dir, "bootstrap.ps1")
ps = ps_path.read_text()
ps = ps.replace("@PASSWORD_PS@", password.replace("'", "''"))
ps = ps.replace("@IMAGE_NAME_PS@", image_name.replace("'", "''"))
ps_path.write_text(ps)

xml_path = pathlib.Path(answer_dir, "autounattend.xml")
xml = xml_path.read_text()
xml = xml.replace("@PASSWORD_XML@", xml_escape(password))
xml = xml.replace("@IMAGE_NAME_XML@", xml_escape(image_name))
xml = xml.replace("@HOSTNAME_XML@", xml_escape(hostname))
if product_key:
    block = (
        "\n        <ProductKey>\n"
        f"          <Key>{xml_escape(product_key)}</Key>\n"
        "          <WillShowUI>Never</WillShowUI>\n"
        "        </ProductKey>"
    )
else:
    block = ""
xml = xml.replace("<!--N8CODE_PRODUCT_KEY-->", block)
xml_path.write_text(xml)
PY
}

if [ -n "$RENDER_DIR" ]; then
  render_answer "$RENDER_DIR"
  printf 'Rendered Windows answer files to %s\n' "$RENDER_DIR"
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  die "workspace-windows-bake.sh must run as root (inside the workspace)"
fi
if ! id -u dev >/dev/null 2>&1; then
  die "the dev user is missing; run scripts/workspace-inplace.sh first"
fi
if [ "$DEPS_ONLY" != "1" ]; then
  if [ ! -c /dev/kvm ]; then
    die "/dev/kvm is not available in this workspace/host; Windows KVM needs nested virtualization"
  fi
  if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    die "/dev/kvm is not readable/writable by the baker (root)"
  fi
  if [ -z "$ISO_ARG" ]; then
    die "set N8CODE_WINDOWS_ISO to a Windows x64 ISO path or https URL"
  fi
fi

ensure_packages() {
  local missing=0 cmd
  for cmd in qemu-system-x86_64 qemu-img genisoimage python3 curl; do
    command -v "$cmd" >/dev/null 2>&1 || missing=1
  done
  if [ "$missing" -eq 0 ]; then
    return 0
  fi
  log "Installing QEMU and ISO tooling"
  apt-get update
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 \
    apt-get install -y --no-install-recommends \
    qemu-system-x86 qemu-utils genisoimage python3 curl ca-certificates \
    xvfb xauth x11-utils freerdp2-x11
}

ensure_kasmvnc() {
  if command -v kasmvncserver >/dev/null 2>&1; then
    return 0
  fi
  log "Installing KasmVNC for the Windows desktop viewer"
  local deb
  deb="$(mktemp "${TMPDIR:-/tmp}/kasmvncserver.XXXXXX.deb")"
  if ! curl --proto '=https' --tlsv1.2 -fL --retry 3 -o "$deb" \
    "https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_ubuntu_noble_1.5.2_amd64.deb" \
    || ! DEBIAN_FRONTEND=noninteractive apt-get install -y "$deb" >/dev/null 2>&1; then
    rm -f "$deb"
    die "could not install KasmVNC"
  fi
  rm -f "$deb"
}

prepare_dir() {
  local dir="$1"
  if [ "$dir" = "/home/dev/.n8code/windows" ] && [ ! -d /home/dev/.n8code ]; then
    install -d -m 0711 -o dev -g dev /home/dev/.n8code
  fi
  install -d -m 0755 -o dev -g dev "$dir"
}

free_gb_at() {
  local dir="$1"
  df -Pk "$dir" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1024 / 1024 }'
}

download_file() {
  local url="$1" dest="$2"
  local tmp="${dest}.part"
  log "Downloading $url"
  mkdir -p "$(dirname "$dest")"
  curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 -o "$tmp" "$url"
  mv -f "$tmp" "$dest"
}

resolve_iso() {
  local source="$1" dest="$2" label="$3"
  case "$source" in
    http://* | https://*)
      if [ ! -s "$dest" ]; then
        download_file "$source" "$dest"
      fi
      printf '%s' "$dest"
      ;;
    *)
      [ -f "$source" ] || die "$label not found: $source"
      printf '%s' "$source"
      ;;
  esac
}

rdp_responds() {
  local port="$1"
  python3 - "$port" <<'PY'
import socket
import sys

port = int(sys.argv[1])
request = bytes.fromhex("030000130ee000000000000100080003000000")
client = socket.socket()
client.settimeout(1.5)
try:
    client.connect(("127.0.0.1", port))
    client.sendall(request)
    response = client.recv(64)
    ok = len(response) >= 4 and response[0] == 0x03
except OSError:
    ok = False
finally:
    client.close()
sys.exit(0 if ok else 1)
PY
}

monitor_cmd() {
  local command="$1"
  python3 - "$MONITOR_SOCK" "$command" <<'PY'
import socket
import sys
import time

socket_path, command = sys.argv[1], sys.argv[2]
client = None
for _ in range(80):
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(2)
        client.connect(socket_path)
        break
    except OSError:
        if client is not None:
            client.close()
        client = None
        time.sleep(0.1)
if client is None:
    sys.exit(1)
try:
    client.sendall((command + "\n").encode())
    time.sleep(0.2)
    try:
        client.recv(4096)
    except OSError:
        pass
finally:
    client.close()
PY
}

send_boot_keys() {
  local socket_path="$1"
  python3 - "$socket_path" <<'PY'
import socket
import sys
import time

socket_path = sys.argv[1]
client = None
for _ in range(150):
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(2)
        client.connect(socket_path)
        break
    except OSError:
        if client is not None:
            client.close()
        client = None
        time.sleep(0.1)
if client is None:
    sys.exit(0)


def send(command: str) -> None:
    try:
        client.sendall((command + "\n").encode())
        time.sleep(0.4)
        try:
            client.recv(4096)
        except OSError:
            pass
    except OSError:
        pass


try:
    # Windows ISO bootfix asks "Press any key to boot from CD or DVD...".
    # Send a single space (not a stream: extra spaces at the boot manager open
    # its menu and hang unattended setup), then one Enter later as a fallback
    # that starts "Windows Setup [EMS Enabled]" if the boot menu appeared.
    time.sleep(2)
    send("sendkey spc")
    time.sleep(3)
    send("sendkey spc")
    time.sleep(8)
    send("sendkey ret")
finally:
    client.close()
PY
}

write_metadata() {
  local created_at
  created_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  N8CODE_BAKE_PASSWORD="$PASSWORD" python3 - \
    "$WINDOWS_DIR/image.json" "$WINDOWS_DIR/credentials.json" \
    "$BASE_IMAGE" "$IMAGE_NAME" "$HOSTNAME_VALUE" "$DISK_GB" "$RAM_MB" "$CPUS" "$created_at" <<'PY'
import json
import os
import pathlib
import sys

image_json, credentials_json, image, image_name, hostname, disk_gb, ram_mb, cpus, created_at = sys.argv[1:10]
meta = {
    "image": image,
    "imageName": image_name,
    "hostname": hostname,
    "diskGb": int(disk_gb),
    "bakeRamMb": int(ram_mb),
    "bakeCpus": int(cpus),
    "user": "Administrator",
    "createdAt": created_at,
    "format": "qcow2",
}
pathlib.Path(image_json).write_text(json.dumps(meta, indent=2) + "\n")
cred_path = pathlib.Path(credentials_json)
cred_path.write_text(
    json.dumps(
        {"username": "Administrator", "password": os.environ["N8CODE_BAKE_PASSWORD"]},
        indent=2,
    )
    + "\n"
)
cred_path.chmod(0o600)
PY
  chown dev:dev "$WINDOWS_DIR/image.json" "$WINDOWS_DIR/credentials.json"
  chmod 0600 "$WINDOWS_DIR/credentials.json"
}

prepare_dir "$WINDOWS_DIR"
prepare_dir "$WINDOWS_DIR/cache"
prepare_dir "$WINDOWS_DIR/logs"

available_gb="$(free_gb_at "$WINDOWS_DIR")"
if [ "$available_gb" -lt "$MIN_FREE_GB" ]; then
  die "not enough free disk at $WINDOWS_DIR: ${available_gb} GiB available, need at least ${MIN_FREE_GB} GiB (set N8CODE_WINDOWS_MIN_FREE_GB to override, but the install needs ~15-20 GiB)"
fi

ensure_packages
ensure_kasmvnc
if [ "$DEPS_ONLY" = "1" ]; then
  log "Windows KVM runtime dependencies installed"
  exit 0
fi

WIN_ISO="$(resolve_iso "$ISO_ARG" "$WINDOWS_DIR/cache/windows.iso" "Windows ISO")"
if [ -n "$VIRTIO_ISO_ARG" ]; then
  VIRTIO_ISO="$(resolve_iso "$VIRTIO_ISO_ARG" "$WINDOWS_DIR/cache/virtio-win.iso" "virtio-win ISO")"
else
  VIRTIO_ISO="$(resolve_iso "$VIRTIO_URL" "$WINDOWS_DIR/cache/virtio-win.iso" "virtio-win ISO")"
fi
chown dev:dev "$WINDOWS_DIR/cache"/* 2>/dev/null || true

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/n8code-windows-bake.XXXXXX")"
SERIAL_LOG="$WORK_DIR/serial.log"
QEMU_LOG="$WORK_DIR/qemu.log"
MONITOR_SOCK="$WORK_DIR/monitor.sock"
PARTIAL_IMAGE="${BASE_IMAGE}.baking"
ANSWER_DIR="$WORK_DIR/answer"
ANSWER_ISO="$WORK_DIR/answer.iso"
QEMU_PID=""
KEY_PID=""

cleanup() {
  if [ -n "${KEY_PID:-}" ]; then
    kill "$KEY_PID" 2>/dev/null || true
  fi
  if [ -n "${QEMU_PID:-}" ]; then
    if kill -0 "$QEMU_PID" 2>/dev/null; then
      monitor_cmd "quit" >/dev/null 2>&1 || true
      sleep 1
      kill "$QEMU_PID" 2>/dev/null || true
    fi
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

log "Generating unattended answer files"
render_answer "$ANSWER_DIR"
genisoimage -quiet -J -R -V N8CODE_ANS -o "$ANSWER_ISO" "$ANSWER_DIR"

log "Creating ${DISK_GB} GiB sparse qcow2 base image ${BASE_IMAGE}"
rm -f "$BASE_IMAGE" "$PARTIAL_IMAGE"
qemu-img create -f qcow2 "$PARTIAL_IMAGE" "${DISK_GB}G" >/dev/null

log "Installing Windows (${IMAGE_NAME}) on KVM; this usually takes 10-30 minutes"
log "Configuration: ${CPUS} vCPU, ${RAM_MB} MiB RAM, base image ${BASE_IMAGE}"
QEMU_CMD=(
  qemu-system-x86_64
  -name n8code-windows-bake
  -machine "pc,accel=kvm"

  -cpu host
  -smp "$CPUS"
  -m "$RAM_MB"
  -drive "file=$PARTIAL_IMAGE,if=none,id=disk,format=qcow2,cache=writeback"
  -device "virtio-scsi-pci,id=scsi"

  -device "scsi-hd,drive=disk,bootindex=2,lun=0"

  -drive "file=$WIN_ISO,media=cdrom,readonly=on,if=ide,index=0"
  -drive "file=$ANSWER_ISO,media=cdrom,readonly=on,if=ide,index=1"
  -drive "file=$VIRTIO_ISO,media=cdrom,readonly=on,if=ide,index=2"

  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${BAKE_RDP_PORT}-:3389"
  -device "virtio-net-pci,netdev=net0"

  -device qemu-xhci
  -device usb-kbd
  -device usb-tablet
  -vga std
  -display none
  -serial "file:$SERIAL_LOG"
  -monitor "unix:$MONITOR_SOCK,server,nowait"
  -boot "order=d,menu=off"
)

"${QEMU_CMD[@]}" >"$QEMU_LOG" 2>&1 &
QEMU_PID=$!
send_boot_keys "$MONITOR_SOCK" &
KEY_PID=$!

log "Waiting for Windows setup + first-logon bootstrap (timeout ${TIMEOUT}s)"
READY=0
DEADLINE=$((SECONDS + TIMEOUT))
while [ "$SECONDS" -lt "$DEADLINE" ]; do
  if rdp_responds "$BAKE_RDP_PORT"; then
    READY=1
    break
  fi
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    rdp_responds "$BAKE_RDP_PORT" && READY=1
    break
  fi
  sleep 5
done

if [ "$READY" != "1" ]; then
  warn "Windows bake did not become RDP-ready"
  [ -s "$SERIAL_LOG" ] && warn "Serial log: $(tail -n 20 "$SERIAL_LOG" | tr '\n' ' ')"
  [ -s "$QEMU_LOG" ] && warn "QEMU log: $(tail -n 20 "$QEMU_LOG" | tr '\n' ' ')"
  cp -f "$SERIAL_LOG" "$WINDOWS_DIR/logs/windows-bake.log" 2>/dev/null || true
  chown dev:dev "$WINDOWS_DIR/logs/windows-bake.log" 2>/dev/null || true
  if [ "${N8CODE_WINDOWS_KEEP_PARTIAL:-0}" = "1" ] && [ -f "$PARTIAL_IMAGE" ]; then
    warn "Keeping the partial Windows disk for diagnosis: $PARTIAL_IMAGE"
  else
    rm -f "$PARTIAL_IMAGE"
  fi
  die "Windows image build failed or timed out"
fi

log "Windows RDP is responding; waiting for the first-logon bootstrap to settle"
sleep 15
if kill -0 "$QEMU_PID" 2>/dev/null; then
  monitor_cmd "system_powerdown" >/dev/null 2>&1 || true
fi
for _ in $(seq 1 45); do
  kill -0 "$QEMU_PID" 2>/dev/null || break
  sleep 2
done
if kill -0 "$QEMU_PID" 2>/dev/null; then
  monitor_cmd "quit" >/dev/null 2>&1 || true
  sleep 2
  kill "$QEMU_PID" 2>/dev/null || true
fi
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""
wait "$KEY_PID" 2>/dev/null || true
KEY_PID=""

[ -s "$PARTIAL_IMAGE" ] || die "Windows disk missing after build"
qemu-img info "$PARTIAL_IMAGE" >/dev/null
chmod 0444 "$PARTIAL_IMAGE"
chown dev:dev "$PARTIAL_IMAGE"
mv -f "$PARTIAL_IMAGE" "$BASE_IMAGE"
cp -f "$SERIAL_LOG" "$WINDOWS_DIR/logs/windows-bake.log" 2>/dev/null || true
chown dev:dev "$WINDOWS_DIR/logs/windows-bake.log" 2>/dev/null || true
write_metadata

log "Windows image ready: $BASE_IMAGE"
log "Administrator credentials: $WINDOWS_DIR/credentials.json (dev-owned, 0600)"
log "Start it with: n8code-windows start"
