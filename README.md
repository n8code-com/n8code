<p align="center">
  <img src="assets/logo-512.png" width="88" height="88" alt="n8code">
</p>

<h1 align="center">n8code public engine</h1>

<p align="center"><sub>The host and workspace engine behind <a href="https://n8code.com">n8code</a></sub></p>

This repository contains the public host and workspace engine for
[n8code](https://n8code.com): the installer, the Incus host profile, the
workspace agent, systemd units and the image/profile scripts. The hosted
control plane and desktop client are separate.

Everything that modifies a host is in this repository so it can be reviewed
before it runs.

## Requirements

- Ubuntu 22.04 or 24.04 on x86_64
- Root access (the installer creates the Incus host configuration)
- At least 10 GB free on `/var` for the workspace image and pool
- Android (Redroid) needs the kernel binder driver; the installer loads
  `binder_linux` and mounts binderfs automatically on Ubuntu/Debian hosts.
  `/dev/kvm` is no longer required for Android.

## Install a host

Create a one-time enrollment token in the n8code dashboard, then run:

```bash
curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll n8_...
```

The installer:

- installs Incus and the `fast` btrfs loop pool (a sparse file: it grows with
  real usage and only caps at 80% of the disk, or disk minus 10 GB, whichever
  is smaller; nothing is reserved up front);
- creates the privileged `n8code-ws` profile and the key-only `n8code` user;
- imports the golden `n8code` image when one is published (pass `--no-image`,
  or publish no image, to install the runtime only and add the image later
  with `n8code update`);
- imports the optional `n8code-site` image and creates the per-host
  `n8code-edge` container when the control plane publishes it;
- installs fail2ban and the boot-persistence units;
- enrolls the host with the control plane;
- installs `/usr/local/bin/n8code`.

It also installs the host Docker workspace runtime (`docker-ce` 27.x + CRIU
via `scripts/docker-host-setup.sh`), loads the Android binder driver and
mounts binderfs (`scripts/n8code-android-binder.sh`), and creates the shared
display + Redroid Android containers (`scripts/n8code-shared-containers.sh`:
`n8code-display`, the `n8code-android-device` Redroid device and the
`n8code-android` KasmVNC/scrcpy viewer/controller). Updating the host never
deletes existing containers or Docker workloads. Pass `--no-docker-runtime` on
a control-plane-only host.

## Where things live on a host

| Path | What |
| --- | --- |
| `/usr/local/bin/n8code` | Host CLI |
| `/etc/n8code/host.env` | Host facts and update source |
| `/opt/n8code/core` | Engine checkout and mounted n8code core (`n8code update` clones/refreshes it; `toolchains/` is gitignored shared runtime data) |
| `/var/lib/n8code` | Update tarball and image build log |
| `/var/lib/docker` | Docker workspace runtime: images, workspace containers, home volumes, CRIU checkpoints |
| `/var/lib/incus` | Incus instances and the `fast` storage pool loop file |
| `/etc/systemd/system/n8code-*.service` | Host and workspace units |

Workspace files live in the Docker home volume `n8code-ws-<id>-home`
(`/var/lib/docker/volumes/.../_data`). Nothing (Node, PHP, …) is installed on the
host itself; toolchains live in workspace container images.

## Remove n8code from a host

```bash
sudo n8code uninstall                # asks first, keeps incus, docker and fail2ban
sudo n8code uninstall --force --yes   # non-interactive, deletes containers
sudo n8code uninstall --purge-packages # also apt-removes incus, docker and criu
```

`uninstall` deletes the n8code Incus containers, the n8code Docker containers,
networks and volumes (workspace data included), the `n8code`/`n8code-site`
images, the `n8code-ws`/`n8code-site`/legacy `cloud9-ws` profiles, the storage
pool and its loop file, the units, `/etc/n8code`, `/var/lib/n8code`,
`/opt/n8code/core`, `/usr/local/bin/n8code`, the sudoers rule and the key-only
host user. It prints the plan first and refuses to delete containers without
`--force`. `fail2ban` is left alone; `incus`, `docker` and `criu` are only
removed with `--purge-packages` (which also deletes `/var/lib/docker`). The
control plane directory `/opt/n8code/app` is never removed.

The control plane Remove server dialog runs the same command with
`--detached`: the host-user removal is scheduled 45 seconds later so the SSH
session that invoked it can finish.

## Supported systems

| System | Incus from | Workspace pool |
|---|---|---|
| Ubuntu 22.04 / 24.04 / 26.04 | Zabbly apt repository | btrfs loop file |
| Debian 12 / 13 | Zabbly apt repository | btrfs loop file |
| Fedora | distribution or `ganto/incus` COPR | btrfs loop file |
| Arch / Manjaro | `extra` | btrfs loop file |
| CentOS Stream, Alma, Rocky, RHEL | `ganto/incus` COPR | **LVM-thin** loop file |

Requirements: x86_64, systemd, root, a kernel with btrfs **or** LVM-thin, and
`losetup`. The RHEL family has no btrfs in the kernel, so the pool uses
LVM-thin there: snapshots still work, creating a workspace is slower. SELinux
must be permissive for privileged workspace containers; the installer switches
it and says so.

The workspace image is amd64 only. arm64 hosts are rejected with a clear error
until an arm64 image is published.

## Publishing

`get.n8code.com` is a static mirror of this repository. Nothing on it talks to
the control plane:

| URL | Object |
|---|---|
| `/` | `n8code` (CloudFront `DefaultRootObject`) |
| `/n8code` | `s3://n8code-get/n8code` |
| `/install-host.sh` | `s3://n8code-get/install-host.sh` |
| `/manifest.json` | `s3://n8code-get/manifest.json` (published image version, fingerprint, sha256, URL) |
| `/downloads/*` | image tarballs and desktop release files |

There is no CloudFront function and no API origin. The bucket allows public
reads on the three installer objects and on `downloads/*`; everything else is
private.

Every push to `main` runs `.github/workflows/publish.yml`, which uploads the
three text files to the bucket and invalidates CloudFront. Secrets needed:
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`, `GET_S3_BUCKET`,
`GET_DISTRIBUTION_ID`.

Publishing an image is an operator action: bake, upload the tarball to
`/downloads/`, then update `manifest.json` with the version, fingerprint,
sha256, URL and size and push. Hosts pick it up on `n8code update`; no
control-plane deploy is involved. The API is used only for enrollment
(`/api/fleet/enroll`, `/enroll/progress`, `/enroll/complete`, `/enroll/fail`).

## Update a host

After a change is pushed to this repository:

```bash
sudo n8code update
```

`update` fetches the public image manifest from the control plane, downloads
the workspace image only when its fingerprint differs from the active alias,
verifies the sha256, imports it, and removes the temporary tarball. It does the
same for the optional `n8code-site` image, then re-fetches `install-host.sh`,
re-applies the profile, units, SSH user, site profile/edge container and image
metadata, and applies the workspace runtime/profile to running `ws-*`
containers. Existing workspaces keep their rootfs; restart them to pick up
image-level changes. A control plane that has not published the site image
leaves site hosting disabled and does not fail the host update.

The installer keeps `/etc/n8code/host.env` current (`N8CODE_IMAGE_VERSION`,
`N8CODE_IMAGE_FINGERPRINT`, `N8CODE_IMAGE_SHA256`, `N8CODE_CONTROL_PLANE`) and
installs the passwordless update rule:

```bash
sudo /usr/local/bin/n8code enable-updates --user <host-user>
```

No full image tarball is kept on the host. The Incus image store keeps the
imported image for rollback and for running workspaces.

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
| `/usr/local/bin/n8code-session` | Lean desktop session launcher |
| `/usr/local/bin/n8code-workspace-profile` | In-place workspace profile applier |
| `/etc/systemd/system/n8code-*.service` | Workspace and host units |
| `/var/lib/n8code` | Update working directory and downloaded runtime files |

The workspace image is built from `workspace/` and `infra/`. See
[`infra/README.md`](infra/README.md).

## Security model

- The host SSH user is key-only, has no password and is only in
  `incus-admin`.
- `/etc/sudoers.d/n8code-update` allows that user to run only
  `/usr/local/bin/n8code update` and `n8code uninstall --force --yes --detached`
  as root. This is intentional: the customer Update button in the control plane
  runs the former and Remove server runs the latter, and the user is already
  `incus-admin`. The rule grants no other sudo commands.
- The host root account is not used by the app.
- Each workspace gets its own SSH key and agent token.
- The control plane holds the fleet/host credentials; the desktop never
  receives them.
- Workspaces are privileged Incus containers so Docker, KVM, Android and
  CRIU checkpointing work. Treat the host as a single-tenant machine.

See [SECURITY.md](SECURITY.md) for reporting.

## Manual install

```bash
sudo ./install-host.sh \
  --image-file /var/lib/n8code/n8code-workspace.tar.gz \
  --ssh-pubkey-file /root/n8code.pub \
  --admin-cidr 203.0.113.0/24
```

## License

MIT. See [LICENSE](LICENSE).
