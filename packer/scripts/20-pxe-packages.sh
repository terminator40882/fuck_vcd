#!/usr/bin/env bash
# PXE-Dienste installieren (dnsmasq = DHCP+TFTP, nginx = HTTP), aber NICHT
# aktivieren - das macht /root/pxe-setup.sh enable bewusst nach dem Deploy.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
F=/tmp/packer-files
echo "==> [20-pxe-packages] PXE-Pakete"

# Dienste während der Installation nicht starten (kein DNS/DHCP im Build-Netz)
printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d
chmod 0755 /usr/sbin/policy-rc.d
trap 'rm -f /usr/sbin/policy-rc.d' EXIT

apt-get -y -q install --no-install-recommends \
    dnsmasq nginx pxelinux syslinux-common nmap cpio gzip

systemctl disable --now dnsmasq nginx 2>/dev/null || true

# nginx: nur die PXE-Site
rm -f /etc/nginx/sites-enabled/default
install -m 0644 "$F/etc/nginx/sites-available/pxe" /etc/nginx/sites-available/pxe
ln -sf ../sites-available/pxe /etc/nginx/sites-enabled/pxe
install -d -m 0755 /srv/http /srv/http/tinycore
cat >/srv/http/index.html <<'HTML'
<!doctype html><title>PXE-Test-Server</title>
<h1>PXE-Test-Server</h1><p>TinyCore-Dateien: <a href="/tinycore/">/tinycore/</a></p>
HTML
nginx -t

# TFTP-Root mit pxelinux (BIOS, lpxelinux = TFTP + HTTP)
install -d -m 0755 /srv/tftp /srv/tftp/pxelinux.cfg
install -m 0644 /usr/lib/PXELINUX/lpxelinux.0 /srv/tftp/
for m in ldlinux.c32 menu.c32 libutil.c32 libcom32.c32; do
    install -m 0644 "/usr/lib/syslinux/modules/bios/$m" /srv/tftp/
done

# Logrotation für das dnsmasq-PXE-Log
cat >/etc/logrotate.d/dnsmasq-pxe <<'ROT'
/var/log/dnsmasq-pxe.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
ROT

echo "==> [20-pxe-packages] fertig"
