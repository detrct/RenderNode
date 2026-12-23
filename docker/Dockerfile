FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    openssh-server \
    ffmpeg \
    python3 \
    python3-venv \
    python3-pip \
    git \
    ca-certificates \
    curl \
    xz-utils \
    procps \
    libxi6 \
    libxrender1 \
    libxxf86vm1 \
    libxfixes3 \
    libgl1 \
    libsm6 \
    libxkbcommon0 \
    libegl1 \
    libglu1-mesa \
    libgomp1 \
    && rm -rf /var/lib/apt/lists/*

# Install official Blender 5.3.1
ARG BLENDER_SERIES=5.3
ARG BLENDER_VERSION=5.3.1
RUN curl -fL --retry 3 -sS -o /tmp/blender.tar.xz \
    "https://download.blender.org/release/Blender${BLENDER_SERIES}/blender-${BLENDER_VERSION}-linux-x64.tar.xz" \
    && mkdir -p /opt/blender \
    && tar -xJf /tmp/blender.tar.xz -C /opt/blender --strip-components=1 \
    && ln -sf /opt/blender/blender /usr/local/bin/blender \
    && rm -f /tmp/blender.tar.xz

# Create root-owned Python venv so agents can run tools but cannot install without approval
RUN python3 -m venv /opt/render-venv \
    && /opt/render-venv/bin/pip install --no-cache-dir --upgrade pip \
    && chmod -R a+rX,go-w /opt/render-venv \
    && printf '#!/bin/sh\nexec /opt/render-venv/bin/python3 "$@"\n' > /usr/local/bin/python3 \
    && printf '#!/bin/sh\nexec /opt/render-venv/bin/python3 "$@"\n' > /usr/local/bin/python \
    && printf '#!/bin/sh\nexec /opt/render-venv/bin/pip "$@"\n' > /usr/local/bin/pip \
    && chmod 0755 /usr/local/bin/python3 /usr/local/bin/python /usr/local/bin/pip

# Root-owned global skills directory (persisted via Docker named volume)
RUN mkdir -p /opt/skills && chown root:root /opt/skills && chmod 0755 /opt/skills

# Replace default Ubuntu 24.04 uid 1000 user with locked legacy placeholder (not in render_agents)
RUN if id ubuntu >/dev/null 2>&1; then userdel -r ubuntu || true; fi \
    && passwd -l root

# SSH host keys are NOT baked into the image: entrypoint.sh creates them in a private volume
RUN mkdir -p /run/sshd /etc/render-node /var/lib/render-queue/tickets \
    && mkdir -p /etc/ssh/host-keys \
    && rm -f /etc/ssh/ssh_host_*

# Install multi-agent config, queue manager, auto-locking wrappers, and request tools
COPY sshd_config /etc/ssh/sshd_render_config
COPY sync-agents.py /usr/local/sbin/sync-agents
COPY entrypoint.sh /usr/local/sbin/entrypoint.sh
COPY render-run.py /usr/local/bin/render-run
COPY render-status.py /usr/local/bin/render-status
COPY request-install.py /usr/local/bin/request-install
COPY request-access.py /usr/local/bin/request-access
COPY rig-info.py /usr/local/bin/rig-info
COPY render-win.py /usr/local/bin/render-win
COPY render-submit.py /usr/local/bin/render-submit
COPY render-wait.py /usr/local/bin/render-wait
COPY render-logs.py /usr/local/bin/render-logs
COPY render-cancel.py /usr/local/bin/render-cancel
COPY agent-gate.py /usr/local/sbin/agent-gate

RUN rm -f /usr/local/bin/blender /usr/local/bin/ffmpeg \
    && printf '#!/bin/sh\nexec /usr/local/bin/render-run --auto --desc "blender" -- /opt/blender/blender "$@"\n' > /usr/local/bin/blender \
    && printf '#!/bin/sh\nexec /usr/local/bin/render-run --auto --desc "ffmpeg" -- /usr/bin/ffmpeg "$@"\n' > /usr/local/bin/ffmpeg \
    && chown root:root /etc/ssh/sshd_render_config \
       /usr/local/sbin/sync-agents \
       /usr/local/sbin/entrypoint.sh \
       /usr/local/bin/render-run \
       /usr/local/bin/render-status \
       /usr/local/bin/request-install \
       /usr/local/bin/request-access \
       /usr/local/bin/rig-info \
       /usr/local/bin/render-win \
       /usr/local/bin/render-submit \
       /usr/local/bin/render-wait \
       /usr/local/bin/render-logs \
       /usr/local/bin/render-cancel \
       /usr/local/sbin/agent-gate \
       /usr/local/bin/blender \
       /usr/local/bin/ffmpeg \
    && chmod 0644 /etc/ssh/sshd_render_config \
    && chmod 0755 /usr/local/sbin/sync-agents \
       /usr/local/sbin/entrypoint.sh \
       /usr/local/bin/render-run \
       /usr/local/bin/render-status \
       /usr/local/bin/request-install \
       /usr/local/bin/request-access \
       /usr/local/bin/rig-info \
       /usr/local/bin/render-win \
       /usr/local/bin/render-submit \
       /usr/local/bin/render-wait \
       /usr/local/bin/render-logs \
       /usr/local/bin/render-cancel \
       /usr/local/sbin/agent-gate \
       /usr/local/bin/blender \
       /usr/local/bin/ffmpeg

# Mount points locked to traversal-only
RUN mkdir -p /render /var/spool/install-requests \
    && chown root:root /render /var/spool/install-requests \
    && chmod 0711 /render /var/spool/install-requests

EXPOSE 2222

CMD ["/usr/local/sbin/entrypoint.sh"]
