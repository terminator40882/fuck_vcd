#!/usr/bin/env bash
# Template vorbereiten: Caches, Leases, Maschinen-ID, SSH-Hostkeys, Logs.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
echo "==> [90-cleanup] Aufräumen"

apt-get -y -q autoremove --purge
apt-get -y -q clean
rm -rf /var/lib/apt/lists/*

# Netz-/Identitätsreste des Builds
rm -f /var/lib/dhcp/*.leases
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -s /etc/machine-id /var/lib/dbus/machine-id
rm -f /etc/ssh/ssh_host_*            # neu erzeugt durch regenerate-ssh-host-keys.service

# Logs leeren
journalctl --rotate >/dev/null 2>&1 || true
journalctl --vacuum-time=1s >/dev/null 2>&1 || true
find /var/log -type f -not -path '/var/log/journal/*' \( -name '*.gz' -o -name '*.[0-9]' \) -delete
find /var/log -type f -not -path '/var/log/journal/*' -exec truncate -s 0 {} +

rm -rf /tmp/packer-files /var/tmp/* /root/.bash_history /var/backups/apply-network
sync
echo "==> [90-cleanup] fertig"
