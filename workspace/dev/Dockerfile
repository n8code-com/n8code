# Dev workspace container image for the Docker runtime.
#
# The platform Incus instance runs this image as one container per
# workspace: the user's terminal, agent and dev servers live here, and
# suspend is a CRIU checkpoint of the whole container. Built on the
# customer's own host from the official Ubuntu base (never shipped as a
# prebuilt blob).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq less openssh-server procps python3 \
      ripgrep sudo tmux unzip vim \
 && rm -rf /var/lib/apt/lists/* \
 && (groupadd -g 1001 dev || true) \
 && (useradd -m -u 1001 -g dev -s /bin/bash dev || true) \
 && printf '%s\n' 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev \
 && chmod 0440 /etc/sudoers.d/dev \
 && mkdir -p /home/dev/workspace /run/sshd \
 && chown -R dev:dev /home/dev

# sshd listens on 22 (the relay's ssh tunnel target, same as the Incus
# workspace sshd) and 12222 (the direct workspace transport port).
RUN printf '%s\n' \
      'Port 22' \
      'Port 12222' \
      'PermitRootLogin no' \
      'PasswordAuthentication no' \
      'KbdInteractiveAuthentication no' \
      'PubkeyAuthentication yes' \
      'UsePAM yes' \
      'X11Forwarding no' \
      'PrintMotd no' \
      'AcceptEnv LANG LC_*' \
      > /etc/ssh/sshd_config.d/n8code.conf

COPY init.sh /usr/local/bin/n8code-dev-init
RUN chmod 0755 /usr/local/bin/n8code-dev-init

EXPOSE 22 12222

# sshd stays PID 1's child for the container lifetime, so terminal work
# (tmux servers, dev servers) sits in a checkpointable process tree.
ENTRYPOINT ["/usr/local/bin/n8code-dev-init"]
