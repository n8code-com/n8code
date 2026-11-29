# Security

Report vulnerabilities privately to the maintainers rather than opening a
public issue.

## Host boundary

- The host installer runs as root because Incus, the storage pool and
  networking require it.
- The application SSH user (`n8code`) is key-only, has no password and is a
  member of `incus-admin`.
- The control plane never gives the host root password or private key to the
  desktop client.
- Workspaces are privileged Incus containers. They are isolated from each
  other by separate containers, but they share the host kernel. Use one host
  per customer/workspace.

## Secrets

- Per-host SSH keys live on the control plane (`data/fleet/`) and are never
  committed.
- Workspace SSH keys and agent tokens are generated per workspace.
- The public repository must never contain `.env`, host IPs, keys or customer
  data.
