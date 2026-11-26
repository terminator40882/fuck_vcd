#!/usr/bin/env bash
# Verwaltungs-Scripts und Konfigs nach /root bzw. /usr/local/lib/vmtools
# installieren und einen Selbsttest fahren.
set -euo pipefail
F=/tmp/packer-files
echo "==> [40-tools] Scripts installieren"

install -d -m 0755 /usr/local/lib/vmtools
install -m 0644 "$F/usr/local/lib/vmtools/common.sh" /usr/local/lib/vmtools/common.sh
install -m 0600 "$F/root/network.conf" "$F/root/pxe.conf" /root/
install -m 0700 "$F/root/apply-network.sh" "$F/root/pxe-setup.sh" /root/
install -m 0644 "$F/root/README.txt" /root/README.txt

install -m 0644 "$F/etc/systemd/system/regenerate-ssh-host-keys.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable regenerate-ssh-host-keys.service

cat >/etc/motd <<'MOTD'

  PXE-Test-Server (Debian 12) - Anleitung: cat /root/README.txt
    Netzwerk : nano /root/network.conf && /root/apply-network.sh
    PXE      : nano /root/pxe.conf && /root/pxe-setup.sh enable

MOTD

echo "==> [40-tools] Selbsttest"
/root/apply-network.sh --check

# PXE-Konfig mit einer statischen Beispiel-Netzkonfig erzeugen + von dnsmasq prüfen lassen
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
cat >"$t/network.conf" <<'NET'
MODE=static
ADDRESS=192.168.10.5
PREFIX=24
GATEWAY=192.168.10.1
DNS=192.168.10.1
NET
/root/pxe-setup.sh -n "$t/network.conf" -p /root/pxe.conf render "$t/out"
grep -q 'dhcp-range=192.168.10.100,192.168.10.150' "$t/out/dnsmasq-pxe.conf"
grep -q 'KERNEL http://192.168.10.5/tinycore/' "$t/out/pxelinux.cfg/default"
echo "==> [40-tools] fertig"
