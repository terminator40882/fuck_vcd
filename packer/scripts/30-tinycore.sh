#!/usr/bin/env bash
# TinyCore Linux herunterladen (md5-geprüft) und Zusatz-Initrd tc-extra.gz mit
# eigener /opt/bootlocal.sh (Banner + Check-in beim PXE-Server) bauen.
set -euo pipefail
F=/tmp/packer-files
TC_VERSION=${TC_VERSION:-17.x}
TC_ARCH=${TC_ARCH:-x86_64}
TC_MIRROR=${TC_MIRROR:-http://tinycorelinux.net}
DEST=/srv/http/tinycore
ENV_FILE=/usr/local/lib/vmtools/tinycore.env
echo "==> [30-tinycore] TinyCore $TC_VERSION ($TC_ARCH)"

case "$TC_ARCH" in
    x86_64) KERNEL=vmlinuz64; INITRD=corepure64.gz ;;
    x86)    KERNEL=vmlinuz;   INITRD=core.gz ;;
    *)      echo "FEHLER: unbekannte TinyCore-Architektur '$TC_ARCH' (x86_64|x86)" >&2; exit 1 ;;
esac
BASE="$TC_MIRROR/$TC_VERSION/$TC_ARCH/release/distribution_files"

download() { # download URL ZIEL
    echo "    lade $1"
    if ! curl -fsSL --retry 5 --retry-delay 5 --connect-timeout 20 -o "$2" "$1"; then
        echo "FEHLER: Download fehlgeschlagen: $1" >&2
        echo "       Internetzugang im Build-Netz? Gibt es die Version '$TC_VERSION' auf $TC_MIRROR?" >&2
        exit 1
    fi
}

install -d -m 0755 "$DEST"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for f in "$KERNEL" "$INITRD"; do
    download "$BASE/$f" "$tmp/$f"
    download "$BASE/$f.md5.txt" "$tmp/$f.md5.txt"
    expected=$(awk '{print $1}' "$tmp/$f.md5.txt")
    actual=$(md5sum "$tmp/$f" | awk '{print $1}')
    if [[ "$expected" != "$actual" ]]; then
        echo "FEHLER: md5 von $f stimmt nicht (erwartet $expected, ist $actual)" >&2
        exit 1
    fi
    echo "    $f: md5 ok ($actual)"
    install -m 0644 "$tmp/$f" "$DEST/$f"
done

# Kernelversion und Netzwerktreiber im Initrd prüfen
listing=$(zcat "$DEST/$INITRD" | cpio -t 2>/dev/null)
KVER=$(sed -n 's#^lib/modules/\([^/]*\)/.*#\1#p' <<<"$listing" | sort -u | tail -n 1)
for drv in vmxnet3 e1000; do
    if grep -q "/$drv\.ko" <<<"$listing"; then
        echo "    Treiber $drv im TinyCore-Initrd vorhanden"
    else
        echo "    WARNUNG: Treiber $drv fehlt im TinyCore-Initrd - Test-VMs mit diesem NIC-Typ bekommen kein Netz" >&2
    fi
done

# Zusatz-Initrd: nur die Datei opt/bootlocal.sh (Verzeichnisrechte bleiben unberührt)
install -D -m 0755 "$F/tinycore/bootlocal.sh" "$tmp/extra/opt/bootlocal.sh"
(cd "$tmp/extra" && echo opt/bootlocal.sh | cpio -o -H newc -R 0:0 --quiet | gzip -9 >"$DEST/tc-extra.gz")
zcat "$DEST/tc-extra.gz" | cpio -t --quiet | grep -qx opt/bootlocal.sh
chmod 0644 "$DEST/tc-extra.gz"
echo "    tc-extra.gz gebaut"

install -d -m 0755 "$(dirname "$ENV_FILE")"
cat >"$ENV_FILE" <<ENV
# TinyCore-Metadaten - erzeugt vom Packer-Build, gelesen von /root/pxe-setup.sh
TC_VERSION=$TC_VERSION
TC_ARCH=$TC_ARCH
TC_KERNEL=$KERNEL
TC_INITRD=$INITRD
TC_EXTRA=tc-extra.gz
TC_KERNEL_VERSION=${KVER:-unbekannt}
TC_BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ENV
chmod 0644 "$ENV_FILE"
cat "$ENV_FILE"
echo "==> [30-tinycore] fertig"
