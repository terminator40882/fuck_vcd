#!/usr/bin/env bash
# Basis-System: Updates, VMware Tools, Netzwerk-Werkzeuge, nur root + SSH.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
echo "==> [10-base] Basis-System"

apt-get update -q
apt-get -y -q full-upgrade
apt-get -y -q install --no-install-recommends \
    open-vm-tools curl ca-certificates ifupdown iproute2 \
    iputils-ping iputils-arping diffutils procps less nano

systemctl enable open-vm-tools

# Sicherstellen: es gibt keinen normalen Benutzer, root hat ein Passwort
users=$(awk -F: '$3 >= 1000 && $3 < 65534 { print $1 }' /etc/passwd)
if [[ -n "$users" ]]; then
    echo "FEHLER: unerwartete Benutzerkonten gefunden: $users" >&2
    exit 1
fi
if [[ "$(passwd -S root | awk '{print $2}')" != P ]]; then
    echo "FEHLER: root hat kein gültiges Passwort (passwd -S root: $(passwd -S root))" >&2
    exit 1
fi

# Root-Login per SSH (auch im Preseed gesetzt - hier nochmal idempotent)
install -d -m 0755 /etc/ssh/sshd_config.d
printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' >/etc/ssh/sshd_config.d/10-root-login.conf
sshd -t

echo "==> [10-base] fertig"
