#!/bin/sh
# -----------------------------------------------------------------------------
# /opt/bootlocal.sh fuer TinyCore - kommt per PXE im Zusatz-Initrd tc-extra.gz
# vom PXE-Test-Server. Laeuft beim Boot im Hintergrund (BusyBox sh).
#
#  1. wartet, bis udhcpc per DHCP eine Adresse bekommen hat
#  2. zeigt das Ergebnis deutlich auf der Konsole (tty1) an
#  3. meldet sich per HTTP beim PXE-Server: GET /checkin?mac=..&ip=..
#     -> dort sichtbar mit: /root/pxe-setup.sh status
# Ergebnis zusaetzlich in /tmp/pxe-test.txt
# -----------------------------------------------------------------------------

RESULT=/tmp/pxe-test.txt
WAIT=90

PXESERVER=""
# shellcheck disable=SC2013 # Kernel-Parameter sind durch Leerzeichen getrennt
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        pxeserver=*) PXESERVER="${arg#pxeserver=}" ;;
    esac
done

say() {
    echo "$*" >>"$RESULT"
    if [ -w /dev/tty1 ]; then echo "$*" >/dev/tty1; else echo "$*" >/dev/console; fi
}

find_ip() {
    for d in /sys/class/net/*; do
        dev=${d##*/}
        [ "$dev" = lo ] && continue
        addr=$(ifconfig "$dev" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p')
        if [ -n "$addr" ]; then
            IFACE=$dev
            IP=$addr
            return 0
        fi
    done
    return 1
}

IFACE=""
IP=""
i=0
while [ $i -lt $WAIT ]; do
    find_ip && break
    i=$((i + 1))
    sleep 1
done

: >"$RESULT"
say ""
say "=================================================================="

if [ -z "$IP" ]; then
    NICS=""
    for d in /sys/class/net/*; do [ "${d##*/}" = lo ] || NICS="$NICS${d##*/} "; done
    say " PXE-TEST: FEHLER - keine IP per DHCP nach ${WAIT}s"
    say "=================================================================="
    say " Netzwerkkarten : ${NICS:-KEINE (Treiber fehlt? NIC-Typ vmxnet3/E1000 nutzen)}"
    say " PXE-Server     : ${PXESERVER:-unbekannt}"
    say " Pruefen: laeuft dnsmasq auf dem PXE-Server? Range erschoepft?"
    say "         /root/pxe-setup.sh status  bzw.  /root/pxe-setup.sh logs"
    say "=================================================================="
    exit 1
fi

MASK=$(ifconfig "$IFACE" | sed -n 's/.*Mask:\([0-9.]*\).*/\1/p')
MAC=$(cat "/sys/class/net/$IFACE/address")
GW=$(route -n | awk '$1 == "0.0.0.0" { print $2; exit }')
DNS=$(awk '/^nameserver/ { printf "%s%s", sep, $2; sep = "," }' /etc/resolv.conf 2>/dev/null)
DOMAIN=$(awk '/^search/ { print $2; exit }' /etc/resolv.conf 2>/dev/null)
HOST=$(hostname)

CHECKIN="uebersprungen (kein pxeserver= auf der Kernel-Kommandozeile)"
if [ -n "$PXESERVER" ]; then
    CHECKIN="FEHLGESCHLAGEN (http://$PXESERVER/checkin nicht erreichbar)"
    n=0
    while [ $n -lt 5 ]; do
        if wget -q -T 5 -O /dev/null \
            "http://$PXESERVER/checkin?mac=$MAC&ip=$IP&mask=$MASK&gw=$GW&dns=$DNS&domain=$DOMAIN&host=$HOST&kernel=$(uname -r)"; then
            CHECKIN="OK - am PXE-Server gemeldet ($PXESERVER)"
            break
        fi
        n=$((n + 1))
        sleep 3
    done
fi

say " PXE-TEST: ERFOLG - TinyCore per PXE gebootet, Netz per DHCP"
say "=================================================================="
say " Interface : $IFACE ($MAC)"
say " IP        : $IP / $MASK"
say " Gateway   : ${GW:-<keins>}"
say " DNS       : ${DNS:-<keine>}"
say " Domain    : ${DOMAIN:-<keine>}"
say " Kernel    : $(uname -r)"
say " Check-in  : $CHECKIN"
say "=================================================================="
say " (erneut anzeigen: cat $RESULT)"
exit 0
