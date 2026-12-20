# Security

Report vulnerabilities privately to the maintainers rather than opening a
public issue.

## Host boundary

- The host installer runs as root because Docker 27.x, CRIU, n8code core and
  the optional shared feature containers require it.
- The application SSH user (`n8code`) is key-only, has no password and is a
  member of the `docker` group so the control plane can manage workspace and
  shared containers.
- The control plane never gives the host root password or private key to the
  desktop client.
- Workspaces are Docker containers. They share the host kernel, so use one
  host per customer/workspace. Incus is not installed on workspace hosts.

## Secrets

- Per-host SSH keys live on the control plane (`data/fleet/`) and are never
  committed.
- Workspace SSH keys and agent tokens are generated per workspace.
- The public repository must never contain `.env`, host IPs, keys or customer
  data.
