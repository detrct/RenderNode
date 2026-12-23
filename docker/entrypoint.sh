#!/bin/sh
set -eu

mkdir -p /etc/ssh/host-keys
chmod 0700 /etc/ssh/host-keys

if [ ! -f /etc/ssh/host-keys/ssh_host_ed25519_key ]; then
    ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/host-keys/ssh_host_ed25519_key
fi
if [ ! -f /etc/ssh/host-keys/ssh_host_rsa_key ]; then
    ssh-keygen -q -t rsa -b 3072 -N "" -f /etc/ssh/host-keys/ssh_host_rsa_key
fi
mkdir -p /run/sshd
chmod 0755 /run/sshd

/usr/local/sbin/sync-agents

exec /usr/sbin/sshd -D -e -f /etc/ssh/sshd_render_config
