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

`update` re-fetches `install-host.sh`, re-applies the profile, units, image
alias and SSH user, and preserves existing workspaces. The golden image is
imported only when the tarball sha256 differs from the active alias, so
unchanged hosts skip the 4 GB import. The settings are read from
`/etc/n8code/host.env`.

Hosts that only expose the key-only `incus-admin` user can run the same command
without root:

```bash
./n8code update
```

That path updates the Incus profile and image alias and reports that host user
and systemd changes still need root.

## Status

```bash
sudo n8code status
```

## What gets installed

| Path | Purpose |
| --- | --- |
| `/etc/n8code/host.env` | Host facts and update source |
| `/etc/n8code/agent.env` | Written inside each workspace at creation |
| `/usr/local/bin/n8code` | Host CLI (`install`, `update`, `status`) |
| `/usr/local/bin/n8code-session` | Lean desktop session launcher |
| `/usr/local/bin/n8code-workspace-profile` | In-place workspace profile applier |
| `/etc/systemd/system/n8code-*.service` | Workspace and host units |
| `/var/lib/n8code` | Image tarball and installer working directory |

The workspace image is built from `workspace/` and `infra/`. See
[`infra/README.md`](infra/README.md).

## Security model

- The host SSH user is key-only, has no password and is only in
  `incus-admin`.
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
