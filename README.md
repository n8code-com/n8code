<p align="center">
  <img src="assets/logo-512.png" width="88" height="88" alt="n8code">
</p>

<h1 align="center">n8code public engine</h1>

<p align="center"><sub>The host and workspace engine behind <a href="https://n8code.com">n8code</a></sub></p>

This repository contains the public host and workspace engine for
[n8code](https://n8code.com): the installer, the Docker workspace runtime
setup, n8code core helpers and toolchains, the Sites Docker runtime, shared
desktop/Android containers and workspace scripts. The hosted control plane and
desktop client are separate.

Everything that modifies a host is in this repository so it can be reviewed
before it runs.

## Requirements

- Ubuntu, Debian, Fedora/RHEL family or Arch on x86_64
- Root access
- At least 10 GB free on `/var` for workspace data and container images
- Android (Redroid), Desktop and Sites are optional shared features: they are
  installed only when requested for the server (`--features sites,display,android`).

## Install a host

Create a one-time enrollment token in the n8code dashboard, then run:

```bash
curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll n8_...
```

The installer shows a full-screen terminal installer (ASCII logo, spinner and
package counter; plain logs when not attached to a TTY) and:

- installs the Docker workspace runtime (`docker-ce` 27.x + CRIU via
  `scripts/docker-host-setup.sh`);
- probes Ubuntu apt mirrors and picks the fastest valid one
  (`scripts/n8code-mirrors.sh`, cached in `/etc/n8code/mirror.env`);
- configures one persistent host-shared swap pool (`scripts/swap-setup.sh`):
  one `/swapfile.n8code` sized to the server's swap target (default half of
  RAM, clamped 2–8 GiB) plus a compressed zram tier when the kernel supports
  it; every workspace container shares this host swap, never a per-workspace
  swapfile;
- installs n8code core at `/opt/n8code/core` (staged releases + shared
  `toolchains/` mounted read-only into workspaces);
- creates the key-only `n8code` user, configures fail2ban and enables
  passwordless updates;
- installs only the shared features selected with `--features`:
  - `display`: the shared `n8code-display` desktop container;
  - `android`: binder setup, `n8code-android-device` (Redroid) and
    `n8code-android` viewer/controller;
  - `sites`: the Docker Sites image `n8code/site:latest` and the per-host
    `n8code-edge` container (Caddy + router) on the `n8code-sites` network;
- enrolls the host with the control plane and installs `/usr/local/bin/n8code`.

Every workspace host is Docker-only: there is no legacy container runtime to
install or configure. User workspace containers (`n8code-ws-*`) and their
volumes are never stopped, restarted or replaced by an update.

## Where things live on a host

| Path | What |
| --- | --- |
| `/usr/local/bin/n8code` | Host CLI |
| `/etc/n8code/host.env` | Host facts, selected features and update source |
| `/opt/n8code/core` | Staged engine releases and shared `toolchains/` |
| `/var/lib/n8code` | Install log and restore points |
| `/var/lib/docker` | Docker workspace runtime: images, containers, volumes, CRIU checkpoints |
| `/swapfile.n8code` | One persistent host swapfile shared by host services and every container (plus optional zram) |
| `/etc/systemd/system/n8code-zram.service` | Compressed RAM swap (zram) unit when the kernel supports it |
| `/usr/local/lib/n8code/n8code-zram-setup.sh` | zram device setup helper |
| `/etc/n8code/swap.env` | Effective swap target (`N8CODE_SWAP_GB`) and zram state (`N8CODE_ZRAM`) |
| `/etc/systemd/system/n8code-*.service` | Host and workspace units |

Workspace files live in the Docker home volume `n8code-ws-<id>-home`.
Toolchains live in `/opt/n8code/core/toolchains`.

## Remove n8code from a host

```bash
sudo n8code uninstall                  # asks first, keeps docker and fail2ban
sudo n8code uninstall --force --yes    # non-interactive, deletes containers
sudo n8code uninstall --purge-packages # also apt-removes docker and criu
```

The control plane Remove server dialog runs the same command with
`--detached`: the host-user removal is scheduled 45 seconds later so the SSH
session that invoked it can finish.

## Supported systems

Ubuntu 22.04 / 24.04, Debian 12 / 13, Fedora, CentOS Stream / Alma / Rocky and
Arch x86_64 with systemd, Docker 27.x + CRIU and root access. Android (Redroid)
needs the kernel binder driver; the installer loads `binder_linux` and mounts
binderfs when `android` is enabled.

## Development checks

The engine is plain shell and Node ESM. The tooling below is dev-only and is
never installed on a host:

```bash
npm install    # Biome + ShellCheck (the wrapper downloads the binary on first use)
npm run lint   # JS lint (Biome) and shell lint (bash -n + ShellCheck)
npm test       # node --test tests/*.test.mjs
npm run check  # lint + tests
```

`npm run lint:js` and `npm run lint:sh` run the two halves separately. The
shell pass syntax-checks every shell file and runs ShellCheck at its default
severity over every runnable shell script, including container entrypoints and
workspace config helpers (`workspace/**`, `scripts/**`, `infra/**`, the
generated `install-host.sh`/`n8code`). The `src/**` shell fragments are
concatenated into those generated artifacts, so they are checked there; run
`bash scripts/build-standalone.sh --check` to confirm the artifacts are current.

After editing `src/` fragments, regenerate the committed bundles and confirm
they are current:

```bash
bash scripts/build-standalone.sh
bash scripts/build-standalone.sh --check
```

## Publishing

`get.n8code.com` is a static mirror of this repository. Nothing on it talks to
the control plane:

| URL | Object |
|---|---|
| `/` | `n8code` (CloudFront `DefaultRootObject`) |
| `/n8code` | `s3://n8code-get/n8code` |
| `/install-host.sh` | `s3://n8code-get/install-host.sh` |
| `/manifest.json` | `s3://n8code-get/manifest.json` |
| `/downloads/*` | desktop release files |

There is no CloudFront function and no API origin. The bucket allows public
reads on the three installer objects and on `downloads/*`; everything else is
private.

Every push to `main` runs `.github/workflows/publish.yml` in verify-only mode
(the commit gets a pass/fail signal). The mirror is published by the last job
of the private repo's Deploy All pipeline, by a manual `publish.yml`
`workflow_dispatch`, or by `npm run publish:get` locally. Secrets needed:
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`, `GET_S3_BUCKET`,
`GET_DISTRIBUTION_ID`.

No prebuilt image is published or downloaded: every host clones this repository
and builds the workspace from source with official upstream packages.
`get.n8code.com` only carries the three text files above; the API is used only
for enrollment (`/api/fleet/enroll`, `/enroll/progress`, `/enroll/complete`,
`/enroll/fail`).

## Update a host

After a change is pushed to this repository:

```bash
sudo n8code update
```

`update` clones the public repository into a staged core release under
`/opt/n8code/core/releases/<id>`, validates it, runs `install-host.sh --update
--yes --no-image`, and switches the `current` symlink atomically. Running
Docker workspaces already mount `/opt/n8code/core` read-only, so they see the
new release immediately — no workspace container is stopped, rebuilt or
recreated, and no image tarball is downloaded. The previous release is kept for
rollback (`n8code update --rollback`).

The installer keeps `/etc/n8code/host.env` current (`N8CODE_ENGINE_COMMIT`,
`N8CODE_ENGINE_VERSION`, `N8CODE_IMAGE_VERSION`, `N8CODE_IMAGE_FINGERPRINT`,
`N8CODE_IMAGE_SHA256`, `N8CODE_CONTROL_PLANE`) and installs the passwordless
update rule. Release identity is `N8CODE_ENGINE_COMMIT` (the public engine Git
commit); `N8CODE_ENGINE_VERSION` is legacy display metadata from `version.json`:

```bash
sudo /usr/local/bin/n8code enable-updates --user <host-user>
```

## Status

```bash
sudo n8code status
```

## What gets installed

| Path | Purpose |
| --- | --- |
| `/etc/n8code/host.env` | Host facts and update source |
| `/etc/n8code/agent.env` | Written inside each workspace at creation |
| `/usr/local/bin/n8code` | Host CLI (`install`, `update`, `uninstall`, `enable-updates`, `status`) |
| `/etc/sudoers.d/n8code-update` | Passwordless `n8code update` and `n8code uninstall` for the key-only host user |
| `/usr/local/bin/n8code-workspace-profile` | In-place workspace profile applier |
| `/etc/systemd/system/n8code-*.service` | Binder and checkpoint helper units |
| `/var/lib/n8code` | Update working directory and downloaded runtime files |

The dev workspace image is built on the host from `workspace/dev/Dockerfile`.
See [`infra/README.md`](infra/README.md).

## Security model

- The host SSH user is key-only, has no password and is only in the
  `docker` group.
- `/etc/sudoers.d/n8code-update` allows that user to run only
  `/usr/local/bin/n8code update` and `n8code uninstall --force --yes --detached`
  as root. This is intentional: the customer Update button in the control plane
  runs the former and Remove server runs the latter, and the user is already
  in the `docker` group. The rule grants no other sudo commands.
- The host root account is not used by the app.
- Each workspace gets its own SSH key and agent token.
- The control plane holds the fleet/host credentials; the desktop never
  receives them.
- Workspaces are privileged Docker containers so nested Docker, KVM, Android
  and CRIU checkpointing work. Treat the host as a single-tenant machine.

See [SECURITY.md](SECURITY.md) for reporting.

## Manual install

```bash
sudo ./install-host.sh \
  --features sites,display,android \
  --swap-gb 4 \
  --ssh-pubkey-file /root/n8code.pub \
  --admin-cidr 203.0.113.0/24
```

## License

MIT. See [LICENSE](LICENSE).
