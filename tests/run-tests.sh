#!/usr/bin/env bash
# =============================================================================
#  Offline-Tests für apply-network.sh / pxe-setup.sh / common.sh
#  Läuft ohne root und ohne echte Netzwerkänderungen (VMT_TEST_MODE=1,
#  gefälschtes /sys und /etc). Aufruf: tests/run-tests.sh
# =============================================================================
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
FILES=$REPO/packer/files
APPLY=$FILES/root/apply-network.sh
PXE=$FILES/root/pxe-setup.sh

export NO_COLOR=1 VMT_TEST_MODE=1
export VMT_LIB_DIR=$FILES/usr/local/lib/vmtools

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

# --- Fixtures -----------------------------------------------------------------
export VMT_SYSFS=$W/sys VMT_ETC=$W/etc
mkdir -p "$W/sys/class/net/lo" "$W/sys/class/net/ens192/device" "$W/etc/network"
printf 'auto lo\niface lo inet loopback\nallow-hotplug ens192\niface ens192 inet dhcp\n' >"$W/etc/network/interfaces"
printf '127.0.0.1\tlocalhost\n127.0.1.1\tpxe-server.localdomain pxe-server\n' >"$W/etc/hosts"

export VMT_TFTP_ROOT=$W/tftp VMT_HTTP_ROOT=$W/http VMT_TC_ENV=$W/tinycore.env
mkdir -p "$W/tftp" "$W/http/tinycore"
for f in lpxelinux.0 ldlinux.c32 menu.c32 libutil.c32 libcom32.c32; do echo x >"$W/tftp/$f"; done
for f in vmlinuz64 corepure64.gz tc-extra.gz; do echo x >"$W/http/tinycore/$f"; done
cat >"$VMT_TC_ENV" <<'EOF'
TC_VERSION=17.x
TC_ARCH=x86_64
TC_KERNEL=vmlinuz64
TC_INITRD=corepure64.gz
TC_EXTRA=tc-extra.gz
TC_KERNEL_VERSION=6.18.35-tinycore64
TC_BUILD_DATE=2026-01-01T00:00:00Z
EOF

GOOD_NET='INTERFACE=auto
MODE=static
ADDRESS=10.20.30.5
PREFIX=24
GATEWAY=10.20.30.1
DNS="10.20.30.1 1.1.1.1"   # Kommentar
DOMAIN=lab.local
HOSTNAME=pxe01'
GOOD_PXE='DHCP_RANGE_START=10.20.30.100
DHCP_RANGE_END=10.20.30.150
DHCP_LEASE_TIME=1h
DHCP_GATEWAY=
DHCP_DNS=
DHCP_DOMAIN=
DHCP_FOREIGN_CHECK=yes
TC_BOOT_ARGS="loglevel=3"
PXE_MENU_TIMEOUT=50'

# --- Mini-Testframework ---------------------------------------------------------
PASS=0 FAILED=0
ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && sed 's/^/        | /' <<<"$2"; }

# expect NAME EXITCODE MUSTER CMD...  (MUSTER = grep -E auf stdout+stderr, leer = egal)
expect() {
    local name=$1 want=$2 pattern=$3 out rc
    shift 3
    out=$("$@" 2>&1); rc=$?
    if [[ $rc -ne $want ]]; then
        bad "$name (exit $rc, erwartet $want)" "$out"
    elif [[ -n "$pattern" ]] && ! grep -qE -- "$pattern" <<<"$out"; then
        bad "$name (Ausgabe enthält nicht /$pattern/)" "$out"
    else
        ok "$name"
    fi
}

net() { printf '%s\n' "$1" >"$W/net.conf"; }
pxe() { printf '%s\n' "$1" >"$W/pxe.conf"; }
# net_with KEY=WERT: GOOD_NET mit ersetzter/ergänzter Zeile
net_with() {
    local key=${1%%=*}
    printf '%s\n' "$GOOD_NET" | grep -v "^$key=" >"$W/net.conf"
    printf '%s\n' "$1" >>"$W/net.conf"
}
pxe_with() {
    local key=${1%%=*}
    printf '%s\n' "$GOOD_PXE" | grep -v "^$key=" >"$W/pxe.conf"
    printf '%s\n' "$1" >>"$W/pxe.conf"
}

# =============================================================================
echo "== common.sh"
# shellcheck source=../packer/files/usr/local/lib/vmtools/common.sh
. "$VMT_LIB_DIR/common.sh"
for ip in 0.0.0.0 10.0.0.1 192.168.10.255 255.255.255.255; do
    ip_valid "$ip" && ok "ip_valid $ip" || bad "ip_valid $ip"
done
for ip in 256.1.1.1 10.0.0 10.0.0.1.2 010.0.0.1 a.b.c.d "" "10.0.0.1 "; do
    ip_valid "$ip" && bad "ip_valid lehnt '$ip' ab" || ok "ip_valid lehnt '$ip' ab"
done
[[ $(prefix_to_mask 24) == 255.255.255.0 && $(prefix_to_mask 20) == 255.255.240.0 ]] && ok "prefix_to_mask" || bad "prefix_to_mask"
in_subnet 10.1.15.200 10.1.0.1 20 && ok "in_subnet /20 ja" || bad "in_subnet /20 ja"
in_subnet 10.1.16.1 10.1.0.1 20 && bad "in_subnet /20 nein" || ok "in_subnet /20 nein"
[[ $(int_to_ip "$(broadcast_int 10.1.2.3 20)") == 10.1.15.255 ]] && ok "broadcast /20" || bad "broadcast /20"

# =============================================================================
echo "== apply-network.sh"
net "$GOOD_NET"
expect "gültige statische Konfig"   0 "Konfiguration ist gültig" "$APPLY" -c "$W/net.conf" --check
expect "dry-run zeigt static-Block" 0 "iface ens192 inet static" "$APPLY" -c "$W/net.conf" --dry-run
expect "dry-run Adresse/Prefix"     0 "address 10.20.30.5/24"    "$APPLY" -c "$W/net.conf" --dry-run
expect "dry-run resolv.conf"        0 "nameserver 1.1.1.1"       "$APPLY" -c "$W/net.conf" --dry-run
expect "dry-run hosts"              0 "127.0.1.1.pxe01.lab.local pxe01" "$APPLY" -c "$W/net.conf" --dry-run
net "MODE=dhcp"
expect "dhcp minimal"               0 "iface ens192 inet dhcp"   "$APPLY" -c "$W/net.conf" --dry-run
net "MODE=dhcp
ADDRESS=1.2.3.4"
expect "dhcp warnt bei ADDRESS"     0 "wird bei MODE=dhcp ignoriert" "$APPLY" -c "$W/net.conf" --check

expect "Datei fehlt"                2 "existiert nicht"          "$APPLY" -c "$W/gibtsnicht.conf" --check
net_with "MODE=statisch";           expect "MODE ungültig"        2 "MODE: 'statisch' ist ungültig" "$APPLY" -c "$W/net.conf" --check
net_with "ADDRESS=10.20.30.300";    expect "ADDRESS ungültig"     2 "keine gültige IPv4"         "$APPLY" -c "$W/net.conf" --check
net_with "ADDRESS=10.20.30.5/24";   expect "ADDRESS mit /prefix"  2 "ohne Prefix"                "$APPLY" -c "$W/net.conf" --check
net_with "ADDRESS=10.20.30.0";      expect "ADDRESS = Netzadresse" 2 "Netzadresse"               "$APPLY" -c "$W/net.conf" --check
net_with "ADDRESS=10.20.30.255";    expect "ADDRESS = Broadcast"  2 "Broadcast"                  "$APPLY" -c "$W/net.conf" --check
net_with "PREFIX=255.255.255.0";    expect "PREFIX als Maske"     2 "nicht als Netzmaske"        "$APPLY" -c "$W/net.conf" --check
net_with "PREFIX=31";               expect "PREFIX 31"            2 "nicht unterstützt"          "$APPLY" -c "$W/net.conf" --check
net_with "GATEWAY=10.20.31.1";      expect "GATEWAY anderes Netz" 2 "nicht im Subnetz"           "$APPLY" -c "$W/net.conf" --check
net_with "GATEWAY=10.20.30.5";      expect "GATEWAY = ADDRESS"    2 "nicht gleich ADDRESS"       "$APPLY" -c "$W/net.conf" --check
net_with 'DNS="10.20.30.1 8.8.8"';  expect "DNS ungültig"         2 "'8.8.8' ist keine"          "$APPLY" -c "$W/net.conf" --check
net_with "DNS=1.1.1.1 8.8.8.8";     expect "Leerzeichen ohne Quotes" 2 "in Anführungszeichen"    "$APPLY" -c "$W/net.conf" --check
net_with 'DNS="1.1.1.1';            expect "offenes Quote"        2 "nicht geschlossen"          "$APPLY" -c "$W/net.conf" --check
net_with "HOSTNAME=pxe_01";         expect "HOSTNAME ungültig"    2 "HOSTNAME: 'pxe_01'"         "$APPLY" -c "$W/net.conf" --check
net_with "INTERFACE=eth7";          expect "Interface fehlt"      2 "existiert nicht.*|Verfügbare" "$APPLY" -c "$W/net.conf" --check
net_with "address=10.20.30.6";      expect "Kleinbuchstaben-Key"  2 "GROSS schreiben"            "$APPLY" -c "$W/net.conf" --check
net_with "FOO=bar";                 expect "unbekannter Key"      2 "Unbekannter Schlüssel 'FOO'" "$APPLY" -c "$W/net.conf" --check
net_with "das ist keine zuweisung"; expect "kaputte Zeile"        2 "Ungültige Zeile"            "$APPLY" -c "$W/net.conf" --check
net "$GOOD_NET
MODE=dhcp";                         expect "doppelter Key"        2 "doppelt definiert"          "$APPLY" -c "$W/net.conf" --check
net "$(printf '%s\n' "$GOOD_NET" | sed 's/$/\r/')"
expect "CRLF-Zeilenenden"           0 "gültig"                   "$APPLY" -c "$W/net.conf" --check
net "MODE=static
ADDRESS=1.2.3
PREFIX=40
GATEWAY=x"
expect "mehrere Fehler auf einmal"  2 "3 Fehler"                 "$APPLY" -c "$W/net.conf" --check
expect "unbekannte Option"          1 "Unbekannte Option"        "$APPLY" --quatsch

# =============================================================================
echo "== pxe-setup.sh"
net "$GOOD_NET"; pxe "$GOOD_PXE"
expect "check ok"                   0 "Alles bereit"             "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
expect "render ok"                  0 "Konfiguration erzeugt"    "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" render "$W/out"
grep -q '^dhcp-range=10.20.30.100,10.20.30.150,255.255.255.0,1h$' "$W/out/dnsmasq-pxe.conf" && ok "dnsmasq dhcp-range" || bad "dnsmasq dhcp-range" "$(cat "$W/out/dnsmasq-pxe.conf")"
grep -q '^dhcp-option=option:router,10.20.30.1$' "$W/out/dnsmasq-pxe.conf" && ok "dnsmasq router aus network.conf" || bad "dnsmasq router"
grep -q '^dhcp-option=option:dns-server,10.20.30.1,1.1.1.1$' "$W/out/dnsmasq-pxe.conf" && ok "dnsmasq dns aus network.conf" || bad "dnsmasq dns"
grep -q '^interface=ens192$' "$W/out/dnsmasq-pxe.conf" && ok "dnsmasq interface" || bad "dnsmasq interface"
grep -q '^dhcp-boot=tag:bios,lpxelinux.0$' "$W/out/dnsmasq-pxe.conf" && ok "dnsmasq dhcp-boot" || bad "dnsmasq dhcp-boot"
grep -q 'INITRD http://10.20.30.5/tinycore/corepure64.gz,http://10.20.30.5/tinycore/tc-extra.gz' "$W/out/pxelinux.cfg/default" && ok "pxelinux INITRD" || bad "pxelinux INITRD" "$(cat "$W/out/pxelinux.cfg/default")"
grep -q 'APPEND pxeserver=10.20.30.5 loglevel=3' "$W/out/pxelinux.cfg/default" && ok "pxelinux APPEND" || bad "pxelinux APPEND"
grep -q '^TIMEOUT 50$' "$W/out/pxelinux.cfg/default" && ok "pxelinux TIMEOUT" || bad "pxelinux TIMEOUT"

pxe_with "DHCP_GATEWAY=none"
"$PXE" -n "$W/net.conf" -p "$W/pxe.conf" render "$W/out2" >/dev/null 2>&1
grep -q '^dhcp-option=option:router$' "$W/out2/dnsmasq-pxe.conf" && ok "DHCP_GATEWAY=none -> kein Router" || bad "DHCP_GATEWAY=none"
pxe_with "PXE_MENU_TIMEOUT=0"
"$PXE" -n "$W/net.conf" -p "$W/pxe.conf" render "$W/out3" >/dev/null 2>&1
grep -q '^DEFAULT tinycore$' "$W/out3/pxelinux.cfg/default" && ! grep -q TIMEOUT "$W/out3/pxelinux.cfg/default" && ok "Timeout 0 -> direkt TinyCore" || bad "Timeout 0"

net "MODE=dhcp"; pxe "$GOOD_PXE"
expect "network.conf MODE=dhcp"     2 "braucht eine feste Adresse" "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
net "$GOOD_NET"
pxe_with "DHCP_RANGE_START=10.20.31.100"; expect "Range anderes Netz"   2 "nicht im Subnetz"     "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_RANGE_START=10.20.30.2";   expect "Range enthält Server" 2 "eigene Adresse"       "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_RANGE_START=10.20.30.1";   expect "Range enthält GW"     2 "Gateway"              "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_RANGE_START=10.20.30.200"; expect "Range vertauscht"     2 "vertauscht"           "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_RANGE_END=10.20.30.255";   expect "Range bis Broadcast"  2 "Broadcast"            "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_RANGE_END=";               expect "Range-Ende fehlt"     2 "DHCP_RANGE_END: fehlt" "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_LEASE_TIME=60s";           expect "Lease zu kurz"        2 "zu kurz"              "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_LEASE_TIME=eine-stunde";   expect "Lease ungültig"       2 "DHCP_LEASE_TIME"      "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "DHCP_GATEWAY=192.168.1.1";      expect "Client-GW fremdes Netz" 2 "nicht im Client-Subnetz" "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with 'TC_BOOT_ARGS="a;reboot"';       expect "Boot-Args unerlaubt"  2 "unerlaubte Zeichen"   "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe_with "PXE_MENU_TIMEOUT=abc";          expect "Timeout ungültig"     2 "PXE_MENU_TIMEOUT"     "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
pxe "$GOOD_PXE"
mv "$W/http/tinycore/tc-extra.gz" "$W/x"
expect "Boot-Datei fehlt"           3 "Boot-Dateien fehlen"      "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" check
mv "$W/x" "$W/http/tinycore/tc-extra.gz"
expect "unbekannter Befehl"         1 "Unbekannter Befehl"       "$PXE" foo
expect "render ohne Ziel"           1 "Zielverzeichnis"          "$PXE" -n "$W/net.conf" -p "$W/pxe.conf" render

# Die ausgelieferten Beispielkonfigs selbst müssen gültig sein
expect "Beispiel network.conf"      0 "gültig"                   "$APPLY" -c "$FILES/root/network.conf" --check
printf 'MODE=static\nADDRESS=192.168.10.5\nPREFIX=24\nGATEWAY=192.168.10.1\n' >"$W/net.conf"
expect "Beispiel pxe.conf"          0 "Alles bereit"             "$PXE" -n "$W/net.conf" -p "$FILES/root/pxe.conf" check

echo
echo "Ergebnis: $PASS ok, $FAILED fehlgeschlagen"
((FAILED == 0))
