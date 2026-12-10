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
- `/dev/kvm` if you want the Android/KVM workload

## Install a host

Create a one-time enrollment token in the n8code dashboard, then run:

```bash
curl -fsSL https://get.n8code.com | sudo bash -s -- --enroll n8_...
```

The installer:

- installs Incus and the `fast` btrfs loop pool;
- creates the privileged `n8code-ws` profile and the key-only `n8code` user;
- imports the golden `n8code-workspace` image;
- imports the optional `n8code-site` image and creates the per-host
  `n8code-edge` container when the control plane publishes it;
- installs fail2ban and the boot-persistence units;
- enrolls the host with the control plane;
- installs `/usr/local/bin/n8code`.

It does not install Docker on the host and does not delete existing
containers or Docker workloads.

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
| `/usr/local/bin/n8code` | Host CLI (`install`, `update`, `enable-updates`, `status`) |
| `/etc/sudoers.d/n8code-update` | Passwordless `n8code update` for the key-only host user |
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
  `/usr/local/bin/n8code update` as root. This is intentional: the customer
  Update button in the control plane runs it, and the user is already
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
