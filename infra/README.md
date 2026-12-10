# Incus workspace image and host scripts

This directory documents the reproducible pieces. The scripts currently live
under `scripts/` so the control plane and dashboard can call the same paths.

Fix propagation: workspace fixes belong in `images/workspace/`,
`scripts/workspace-inplace.sh` and the bake scripts, and must be published into
the image. Host fixes belong in `scripts/install-incus-host.sh` and must be
rerun on both OVH and Contabo. Control-plane fixes are deployed with the control
plane, not copied into the host installer. See `AGENTS.md` and `plans/README.md`.

| Artifact | Path |
|---|---|
| Host installer | `scripts/install-incus-host.sh` |
| In-place workspace profile | `scripts/workspace-inplace.sh` |
| Project checkpoint runtime | `scripts/workspace-checkpoint-runtime.sh` |
| Lean session launcher | `images/workspace/config/n8code-session.sh` |
| KasmVNC desktop | `images/workspace/config/n8code-kasmvnc.sh` |
| Android AVD runtime helper | `scripts/workspace-android.sh` |
| Android SDK/AVD image bake | `scripts/workspace-android-bake.sh` |
| Site runtime server | `workspace/site/server.mjs` |
| Per-host edge router | `workspace/edge/router.mjs`, `workspace/edge/Caddyfile` |
| Site image bake | `scripts/site-image-bake.sh` |
| Site runtime in-place update | `scripts/site-inplace.sh` |
| Stable image manifest | `data/stable-image.json` (gitignored, host-local) |
| Exported image | `data/n8code.tar.gz` (gitignored, ~4.3 GB) |

The current exported image is `n8code`, version
`2026.12.09-agent-runtimes` (~4.3 GB). It keeps the KasmVNC-only desktop,
Android SDK 35/emulator/`n8code` AVD, Firefox, the Docker/CRIU checkpoint
runtime, `mise` and `uv`. It bakes **no agent CLI**. The image carries the base
agent runtimes only (`node`/`npm`, `python3`/`pipx`, `uv`, `git`, `curl`); the
Agent panel installs the selected CLI from its official source inside the
workspace on first use and launches it with full-permission flags. The old
`n8code-workspace` alias is migrated automatically by the host installer. The
control plane also installs `/usr/local/bin/n8code-android` on start for
workspaces that predate the image and applies the browser profile when Firefox
or the wrapper is missing. Hosts without `/dev/kvm` keep the image but run the
AVD only in software mode.

## Hosted server enrollment

`get.n8code.com` is served by Caddy and rewrites `/` to the control plane's
`/api/fleet/installer.sh`. The wrapper (`scripts/get-n8code-install.sh`) claims a
one-time token, downloads `scripts/install-incus-host.sh` and the current image
from `/api/fleet/image/n8code.tar.gz`, verifies both sha256 values,
runs the host installer, and reports completion. Enrollment tokens are created
by the authenticated app (`POST /api/fleet/enrollments`) and expire after 30
minutes. See `plans/host-enrollment.md`.

## Site runtime and per-host edge

The deploy product uses one optional public image, `n8code-site`, for both
per-site Incus containers and the per-host `n8code-edge` container:

- `workspace/site/server.mjs` serves a static deployment or proxies to the app
  in a site container on port 8080.
- `workspace/edge/router.mjs` maps a verified Host to a site container's
  `private-ip:8080`, handles WebSocket traffic and answers Caddy's on-demand TLS
  ask request. It holds no site data.
- `workspace/edge/Caddyfile` is the direct-mode TLS front. On shared hosts
  (OVH Singapore, Contabo Europe) the existing front Caddy/HAProxy keeps
  80/443 and proxies to the edge router on 8080; Caddy is disabled there.

Bake the image on an Incus host:

```bash
sudo bash scripts/site-image-bake.sh
incus image export n8code-site /var/lib/n8code/n8code-site --quiet
sha256sum /var/lib/n8code/n8code-site.tar.gz
```

The control plane publishes the tarball and a `data/stable-site-image.json`
manifest. The public updater downloads it only when the manifest contains a
matching `site` object and imports it before re-running the host installer. The
installer creates the unprivileged `n8code-site` profile and the
`n8code-edge` container; it never creates per-site containers. The private
control plane creates one `site-<id>` container per activated site, writes
`/etc/n8code/site.json`, enables `n8code-site.service` and pushes the edge route
table.

Direct hosts get Incus proxy devices for 80/443. Shared hosts keep the existing
front and need a one-time fallback to the edge container's bridge address; that
fallback is applied by the private control-plane deploy, not by the public host
updater, so a host update cannot break mail, Forgejo or the control plane.

## Export the current image

Run this as the `n8code` host user (or root); `/var/lib/n8code` is normally
root/ubuntu-owned and not writable by `n8code`.

```bash
incus image export n8code /home/n8code/n8code --quiet
sha256sum /home/n8code/n8code.tar.gz
# copy the .tar.gz to data/n8code.tar.gz on the control-plane machine
```

## Build/update notes

There is no fully reproducible Incus image build script yet. `infra/incus/provision.sh`
is a package-list/starting point copied from the old Packer build; it still
expects uploaded `/tmp/n8code-*` files and enables UFW, so it is not used by the
stable image. Agent CLIs are **not** baked; the control plane installs the
selected CLI from its official source on first use. The image is patched by
launching a temporary container from the current alias, applying
`scripts/workspace-inplace.sh`, then publishing:

```bash
incus init n8code n8code-image-patch -p n8code-ws --quiet
incus start n8code-image-patch
# Install the local history helper before the profile runs so it can enable
# n8code-history.service. The control plane also uploads it at workspace start.
# Public engine path: workspace/agent/n8code-history.mjs. Private app checkout:
# images/workspace/agent/n8code-history.mjs.
incus file push workspace/agent/n8code-history.mjs n8code-image-patch/tmp/n8code-history
incus exec n8code-image-patch -- install -m 0755 /tmp/n8code-history /usr/local/bin/n8code-history
# Install the customer backup helper. `workspace-inplace.sh` installs restic,
# sshpass and this helper from /tmp/n8code-backup.
incus file push workspace/backup/n8code-backup n8code-image-patch/tmp/n8code-backup
# Install the deploy helper. `workspace-inplace.sh` installs it from
# /tmp/n8code-deploy.
incus file push workspace/deploy/n8code-deploy n8code-image-patch/tmp/n8code-deploy
# Run the script by path so it installs itself as
# /usr/local/bin/n8code-workspace-profile as well as applying the profile.
incus exec n8code-image-patch -- bash -c 'cat > /tmp/workspace-inplace.sh' < scripts/workspace-inplace.sh
incus exec n8code-image-patch -- bash /tmp/workspace-inplace.sh
# Verify the backup runtime before publishing.
incus exec n8code-image-patch -- bash -lc 'command -v restic; test -x /usr/local/bin/n8code-backup && echo backup-ok; restic version | head -1'
# Verify the agent runtimes (no agent CLI is baked).
incus exec n8code-image-patch -- bash -lc 'command -v node npm pipx uv git curl; echo runtimes-ok'
# Install the Android AVD runtime helper (the control plane also installs it at
# workspace start, but the image should carry it).
incus file push scripts/workspace-android.sh n8code-image-patch/tmp/n8code-android
incus exec n8code-image-patch -- install -m 0755 /tmp/n8code-android /usr/local/bin/n8code-android
# Bake the Android SDK, emulator and the n8code AVD. This downloads roughly
# 3-4 GB and adds about 6 GB to the image. Do not boot the AVD before publish:
# first boot writes a multi-gigabyte userdata image. The script also installs
# scrcpy 5.x from upstream because Ubuntu's 1.25 cannot drive Android 15.
incus file push scripts/workspace-android-bake.sh n8code-image-patch/tmp/workspace-android-bake.sh
incus exec n8code-image-patch -- bash /tmp/workspace-android-bake.sh
# Bake the checkpoint runtime (Docker 27.5.1 + containerd 1.7.27 + CRIU). The
# patch instance must inherit the privileged/seccomp-off n8code-ws profile.
incus file push scripts/workspace-checkpoint-runtime.sh n8code-image-patch/usr/local/bin/n8code-checkpoint-runtime
incus exec n8code-image-patch -- chmod 0755 /usr/local/bin/n8code-checkpoint-runtime
incus exec n8code-image-patch -- env N8CODE_ALLOW_DOCKER_RESTART=1 /usr/local/bin/n8code-checkpoint-runtime
# Do not bake the watcher's runtime history from the patch container.
incus exec n8code-image-patch -- systemctl stop n8code-history.service || true
incus exec n8code-image-patch -- rm -rf /home/dev/.n8code/history
incus stop n8code-image-patch
incus publish n8code-image-patch --alias n8code --reuse --expire 2099-01-01T00:00:00Z
incus delete --force n8code-image-patch
```

### Storage pool growth

`install-host.sh` now grows the btrfs loop pool into the host's unused disk on
every install and update. It leaves a **10 GB host reserve**, caps the pool at
80% of the disk, never shrinks, and grows online with `truncate` + `losetup -c`
+ `btrfs filesystem resize max`. Existing containers and their data are not
moved. Override the reserve with `N8CODE_POOL_RESERVE_GB` (default `10`).

### Local history

`workspace/agent/n8code-history.mjs` snapshots saved file versions under
`~/.n8code/history` and backs the Explorer Timeline. `workspace-inplace.sh`
installs `n8code-history.service` and enables it when the helper exists;
`infra/provision.sh` installs both for a from-scratch build. The control plane
also uploads the helper and re-applies the profile when a workspace starts, so
an existing workspace gets it on its next start without a re-bake. The watcher
can be disabled per workspace in **Settings → Timeline**.


### Browser bake (profile `2026.11.29-firefox`)

The profile installs Firefox 161.0 from the Mozilla APT repository (pinned so
Ubuntu's `1:1snap1` snap shim does not win), `xdg-utils`, a
`/usr/local/bin/xdg-open` wrapper, Firefox policies and the `dev` user's
default-browser mapping. The bake container needs outbound network for the
~94 MB Firefox download; the profile writes `/etc/n8code/browser-profile` when
it succeeds and the control plane re-applies the profile if Firefox or the
wrapper is missing.

For a profile-only change like this one, start from the current Android alias
and skip the Android/checkpoint bake steps after verifying the inherited files:

```bash
incus init n8code n8code-image-patch-firefox -p n8code-ws --quiet
incus start n8code-image-patch-firefox
incus exec n8code-image-patch-firefox -- bash -c 'cat > /tmp/workspace-inplace.sh' < scripts/workspace-inplace.sh
incus exec n8code-image-patch-firefox -- bash /tmp/workspace-inplace.sh
incus exec n8code-image-patch-firefox -- bash -lc 'firefox --version; command -v xdg-open; test -x /usr/local/bin/n8code-android && echo android-ok'
# -> Mozilla Firefox 161.0; /usr/local/bin/xdg-open; android-ok

# Optional desktop smoke test (clean the test profile afterwards):
incus exec n8code-image-patch-firefox -- systemctl start n8code-kasmvnc
incus exec n8code-image-patch-firefox -- runuser -u dev -- env HOME=/home/dev DISPLAY=:1 /usr/local/bin/xdg-open http://127.0.0.1:6080
incus exec n8code-image-patch-firefox -- bash -lc 'rm -rf /home/dev/.mozilla /home/dev/.cache/mozilla /home/dev/.vnc/n8code-image-patch-firefox:1.*'
incus stop n8code-image-patch-firefox
incus publish n8code-image-patch-firefox --alias n8code --reuse --expire 2099-01-01T00:00:00Z
```

Firefox logs `Sandbox: CanCreateUserNamespace() unshare(CLONE_NEWPID): EPERM` in
the privileged Incus container and falls back to a weaker content sandbox. It
still launches and renders; `MOZ_DISABLE_CONTENT_SANDBOX=1` was not needed. If
pages break, test that fallback in a temporary container before baking it in.

The Firefox bake keeps the Android AVD baseline; do not re-run the 6 GB Android
bake unless the Android SDK itself changed. The checkpoint runtime is installed
by the control plane on workspace start, not by the image.

### SSH keepalive

The profile's sshd drop-in is not only about channel count. It also sets
`ClientAliveInterval 30`, `ClientAliveCountMax 8` and `TCPKeepAlive yes` so an
idle terminal transport is not mistaken for a dead client. The browser terminal
WebSocket has its own 20-second heartbeat because the production HAProxy TCP
frontend closes idle streams after 60 seconds.

### Desktop transport (KasmVNC only)

The profile ships one desktop transport:

- KasmVNC serves HTTP inside the SSH tunnel (`require_ssl: false`), binds
  `0.0.0.0` on the private Incus network, and reads
  `/etc/n8code/desktop.conf` for the geometry.
- The bootstrap/profile always resets `/home/dev/.kasmpasswd` to `n8codevnc`;
  older images had an unknown baked password and returned 401.
- `n8code-xfdesktop.service` keeps `xfdesktop` alive and the default
  `xfce4-desktop.xml` supplies the VNC-0 backdrop.
- `/usr/local/bin/n8code-desktop-terminal` reads the workspace choice from
  `~/.config/n8code/desktop-terminal` (written by the control plane) and opens
  XFCE Terminal, XTerm or rxvt-unicode. The packaged XFCE entry and the
  `TerminalEmulator` helper both route through it.
- `DefaultTasksMax=infinity`, `UserTasksMax=infinity` and per-unit
  `TasksMax=infinity` remove the 153-task systemd cap that killed desktop apps.
- light-locker is removed.
- noVNC, xrdp, Selkies and the web preview are deleted from the image. The
  Android AVD panel uses a second KasmVNC instance on display `:2`, not noVNC.
- `n8code-session start` starts KasmVNC only; `stop` and `status` cover the
  KasmVNC, xfdesktop and OpenCode units. The control plane calls the launcher
  automatically for a running workspace when the Desktop component is present;
  the unit itself stays disabled at boot.

Rebuild/publish as usual, export, update `data/stable-image.json`, and roll
both hosts. The image profile fix also reaches existing workspaces through
`scripts/workspace-inplace.sh` on their next start.



The `n8code-ws` profile is intentionally **privileged with the Incus seccomp
policy disabled** so CRIU can checkpoint nested Docker containers. Workspace
root can affect the VPS host; only use this profile on single-tenant hosts with
trusted users. Docker is pinned to 27.5.1 because Docker 28+ cannot restore
bridge-network checkpoints (moby/moby#50750). If an older image ships Docker
29, the control plane's checkpoint runtime downgrades it on the first workspace
start.

Then export the tarball, update `data/stable-image.json` (version, fingerprint
and sha256), and use the control plane's **Update all nodes** action or
`POST /api/fleet/nodes/:id/update`. Adding a reproducible build from
`images/workspace` is an open task in `plans/incus-host-install.md`.
