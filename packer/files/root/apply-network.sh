#!/usr/bin/env bash
# =============================================================================
#  /root/apply-network.sh - wendet /root/network.conf auf diese VM an.
#
#  Ablauf: Konfig prüfen -> Vorabchecks (Link, IP-Konflikt) -> Backup ->
#          /etc/network/interfaces, resolv.conf, hostname, hosts schreiben ->
#          Interface neu starten -> Ergebnis prüfen -> bei Fehler Rollback.
#
#  Exit-Codes: 0 ok | 1 Aufruf | 2 Konfigfehler (nichts geändert)
#              3 Systemfehler | 4 Anwenden fehlgeschlagen (zurückgerollt)
# =============================================================================
set -uo pipefail

VMT_LIB_DIR="${VMT_LIB_DIR:-/usr/local/lib/vmtools}"
# shellcheck source=../usr/local/lib/vmtools/common.sh
if ! . "$VMT_LIB_DIR/common.sh" 2>/dev/null; then
    echo "[FEHLER] Bibliothek $VMT_LIB_DIR/common.sh fehlt - Image beschädigt?" >&2
    exit 3
fi

SELF=$(basename "$0")
CONFIG=/root/network.conf
ETC="${VMT_ETC:-/etc}"
BACKUP_ROOT=/var/backups/apply-network
ACTION=apply
ASSUME_YES=0
ROLLBACK=1

usage() {
    cat <<EOF
Aufruf: $SELF [Optionen]

Wendet die Netzwerkkonfiguration aus $CONFIG auf diese VM an.

Optionen:
  -c, --config DATEI   andere Konfigdatei verwenden (Standard: $CONFIG)
      --check          nur Konfiguration prüfen, nichts ändern
  -n, --dry-run        zeigen, welche Dateien wie geschrieben würden
  -y, --yes            ohne Rückfrage anwenden
      --no-rollback    bei Fehler NICHT auf die alte Konfig zurückrollen
  -h, --help           diese Hilfe

Log: /var/log/apply-network.log   Backups: $BACKUP_ROOT/<zeitstempel>/
EOF
}

while (($#)); do
    case "$1" in
        -c|--config)   [[ $# -ge 2 ]] || fail "$EX_USAGE" "$1 braucht einen Dateinamen."; CONFIG=$2; shift ;;
        --check)       ACTION=check ;;
        -n|--dry-run)  ACTION=dry-run ;;
        -y|--yes)      ASSUME_YES=1 ;;
        --no-rollback) ROLLBACK=0 ;;
        -h|--help)     usage; exit 0 ;;
        *)             log_error "Unbekannte Option: $1"; usage >&2; exit "$EX_USAGE" ;;
    esac
    shift
done

if [[ "$ACTION" == apply ]]; then
    require_root
    [[ "$VMT_TEST_MODE" == 1 ]] || VMT_LOG_FILE=/var/log/apply-network.log
    _log_file INFO "----- $SELF gestartet (Konfig: $CONFIG) -----"
fi

# -----------------------------------------------------------------------------
# 1. Konfiguration prüfen
# -----------------------------------------------------------------------------
log_step "Prüfe $CONFIG"
load_network_config "$CONFIG"
report_config_errors || fail "$EX_CONFIG" "Konfiguration fehlerhaft - es wurde NICHTS geändert." \
    "Datei korrigieren:  nano $CONFIG" "Danach erneut:      $SELF --check"

resolve_interface "$NET_IFACE"
IF=$RESOLVED_IFACE
FQDN=""
[[ -n "$NET_HOSTNAME" ]] && FQDN=$NET_HOSTNAME${NET_DOMAIN:+.$NET_DOMAIN}

log_ok "Konfiguration ist gültig."
log_info "Interface : $IF${NET_IFACE:+ (INTERFACE=$NET_IFACE)}"
log_info "Modus     : $NET_MODE"
if [[ "$NET_MODE" == static ]]; then
    log_info "Adresse   : $NET_ADDRESS/$NET_PREFIX (Netzmaske $(prefix_to_mask "$NET_PREFIX"))"
    log_info "Gateway   : ${NET_GATEWAY:-<keins>}"
    log_info "DNS       : ${NET_DNS[*]:-<keine>}"
fi
[[ -n "$NET_DOMAIN" ]]   && log_info "Domain    : $NET_DOMAIN"
[[ -n "$NET_HOSTNAME" ]] && log_info "Hostname  : $FQDN"

[[ "$ACTION" == check ]] && exit "$EX_OK"

# -----------------------------------------------------------------------------
# 2. Zieldateien erzeugen
# -----------------------------------------------------------------------------
render_interfaces() {
    cat <<EOF
# ERZEUGT von /root/apply-network.sh am $(date '+%F %T') aus $CONFIG
# Nicht von Hand bearbeiten - stattdessen $CONFIG ändern und das Script
# erneut ausführen.

source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto $IF
EOF
    if [[ "$NET_MODE" == dhcp ]]; then
        echo "iface $IF inet dhcp"
    else
        echo "iface $IF inet static"
        echo "    address $NET_ADDRESS/$NET_PREFIX"
        [[ -n "$NET_GATEWAY" ]] && echo "    gateway $NET_GATEWAY"
    fi
}

render_resolv() {
    local d
    echo "# ERZEUGT von /root/apply-network.sh aus $CONFIG"
    [[ -n "$NET_DOMAIN" ]] && echo "search $NET_DOMAIN"
    for d in "${NET_DNS[@]}"; do echo "nameserver $d"; done
}

render_hosts() {
    local src="$ETC/hosts" names="$FQDN"
    [[ "$FQDN" != "$NET_HOSTNAME" ]] && names="$FQDN $NET_HOSTNAME"
    if [[ -f "$src" ]] && grep -q '^127\.0\.1\.1[[:space:]]' "$src"; then
        sed "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t$names/" "$src"
    else
        [[ -f "$src" ]] && cat "$src"
        printf '127.0.1.1\t%s\n' "$names"
    fi
}

NEW_INTERFACES=$(render_interfaces)
WRITE_RESOLV=0
if [[ "$NET_MODE" == static ]] && ((${#NET_DNS[@]} > 0)); then
    WRITE_RESOLV=1
    NEW_RESOLV=$(render_resolv)
elif [[ "$NET_MODE" == static ]]; then
    log_warn "Keine DNS-Server (DNS=) angegeben - /etc/resolv.conf bleibt unverändert."
fi
WRITE_HOST=0
if [[ -n "$NET_HOSTNAME" ]]; then
    WRITE_HOST=1
    NEW_HOSTS=$(render_hosts)
fi

show_file() { # show_file ZIELDATEI INHALT
    local target=$1 content=$2
    echo
    echo "----- $target -----"
    if [[ -f "$target" ]] && command -v diff >/dev/null; then
        diff -u --label "$target (aktuell)" --label "$target (neu)" "$target" <(printf '%s\n' "$content") \
            && echo "(unverändert)"
    else
        printf '%s\n' "$content"
    fi
}

if [[ "$ACTION" == dry-run ]]; then
    log_step "Dry-Run: folgende Dateien würden geschrieben"
    show_file "$ETC/network/interfaces" "$NEW_INTERFACES"
    ((WRITE_RESOLV)) && show_file "$ETC/resolv.conf" "$NEW_RESOLV"
    if ((WRITE_HOST)); then
        show_file "$ETC/hostname" "$NET_HOSTNAME"
        show_file "$ETC/hosts" "$NEW_HOSTS"
    fi
    echo
    log_ok "Dry-Run beendet - nichts geändert. Anwenden mit: $SELF"
    exit "$EX_OK"
fi

# -----------------------------------------------------------------------------
# 3. Vorabchecks
# -----------------------------------------------------------------------------
log_step "Vorabchecks"
require_cmd ip ifup ifdown

if [[ "$(cat "$VMT_SYSFS/class/net/$IF/carrier" 2>/dev/null)" == 0 ]]; then
    log_warn "Interface $IF hat keinen Link (Kabel 'nicht verbunden')."
    log_hint "In vCenter/Cloud Director prüfen: vNIC 'Verbunden' und 'Beim Einschalten verbinden' aktiv? Richtiges Netz?"
fi

CURRENT_IPS=$(iface_ipv4 "$IF" | paste -sd ' ')
log_info "Aktuelle IPv4 auf $IF: ${CURRENT_IPS:-<keine>}"

if [[ "$NET_MODE" == static ]] && [[ " $CURRENT_IPS " != *" $NET_ADDRESS/"* ]]; then
    if command -v arping >/dev/null && ip link show "$IF" 2>/dev/null | grep -q 'state UP'; then
        # arping -D: Rückgabe 0 = Adresse frei, 1 = jemand antwortet (Konflikt)
        if ! dad_out=$(arping -D -c 2 -w 3 -I "$IF" "$NET_ADDRESS" 2>&1); then
            owner=$(grep -oE '\[[0-9A-Fa-f:]{17}\]' <<<"$dad_out" | sort -u | paste -sd ' ')
            fail "$EX_CONFIG" "Die Adresse $NET_ADDRESS ist im Netz bereits belegt${owner:+ (MAC $owner)} - es wurde NICHTS geändert." \
                "Andere ADDRESS in $CONFIG wählen oder das andere Gerät abschalten."
        fi
        log_ok "Adresse $NET_ADDRESS ist im Netz frei (ARP-Check)."
    else
        log_warn "IP-Konfliktprüfung übersprungen (Interface down oder arping fehlt)."
    fi
fi

if [[ -n "${SSH_CONNECTION:-}" ]]; then
    log_warn "Du bist per SSH verbunden (${SSH_CONNECTION%% *} -> $(echo "$SSH_CONNECTION" | awk '{print $3}'))."
    log_hint "Ändert sich die Adresse, bricht die Sitzung ab. Das Script läuft trotzdem zu Ende"
    log_hint "und rollt bei Fehlern zurück. Ergebnis danach in /var/log/apply-network.log."
    log_hint "Sicherer: über die VM-Konsole (vCenter / Cloud Director Web-Konsole) ausführen."
fi

if ((ASSUME_YES == 0)) && [[ -t 0 ]]; then
    read -r -p "Konfiguration jetzt auf $IF anwenden? [j/N] " answer
    [[ "$answer" =~ ^[jJyY]$ ]] || { log_info "Abgebrochen - nichts geändert."; exit "$EX_OK"; }
fi

# Ab hier darf ein Abriss der SSH-Verbindung das Script nicht mehr beenden.
trap '' HUP PIPE

# -----------------------------------------------------------------------------
# 4. Backup + Anwenden
# -----------------------------------------------------------------------------
log_step "Sichere aktuelle Konfiguration"
if ! { mkdir -p "$BACKUP_ROOT" && BACKUP_DIR=$(mktemp -d "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-XXXX"); }; then
    fail "$EX_SYSTEM" "Backup-Verzeichnis unter $BACKUP_ROOT konnte nicht angelegt werden - es wurde NICHTS geändert." "Platte voll? (df -h)"
fi
for f in network/interfaces resolv.conf hostname hosts; do
    if [[ -e "$ETC/$f" ]]; then
        mkdir -p "$BACKUP_DIR/$(dirname "$f")"
        cp -a "$ETC/$f" "$BACKUP_DIR/$f" || fail "$EX_SYSTEM" "Backup von $ETC/$f fehlgeschlagen."
    fi
done
OLD_HOSTNAME=$(hostname 2>/dev/null)
log_ok "Backup unter $BACKUP_DIR"

write_file() { # write_file ZIEL INHALT  (atomar über temp-Datei)
    local target=$1 content=$2 tmp
    if [[ -L "$target" ]]; then
        log_warn "$target ist ein Symlink ($(readlink "$target")) - wird durch eine Datei ersetzt."
        rm -f "$target"
    fi
    tmp=$(mktemp "$target.XXXXXX") || return 1
    printf '%s\n' "$content" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$target"
}

iface_down() {
    ifdown --force "$IF" >>"$IFLOG" 2>&1 || true
    ip -4 addr flush dev "$IF" >>"$IFLOG" 2>&1 || true
}

IFLOG=$(mktemp)
log_step "Wende neue Konfiguration auf $IF an"
iface_down

ok=1
write_file "$ETC/network/interfaces" "$NEW_INTERFACES" || { log_error "Schreiben von $ETC/network/interfaces fehlgeschlagen."; ok=0; }
if ((ok && WRITE_RESOLV)); then
    write_file "$ETC/resolv.conf" "$NEW_RESOLV" || { log_error "Schreiben von $ETC/resolv.conf fehlgeschlagen."; ok=0; }
fi
if ((ok && WRITE_HOST)); then
    { write_file "$ETC/hostname" "$NET_HOSTNAME" && write_file "$ETC/hosts" "$NEW_HOSTS" && hostname "$NET_HOSTNAME"; } ||
        { log_error "Setzen des Hostnamens fehlgeschlagen."; ok=0; }
fi

if ((ok)); then
    log_info "ifup $IF ... (bei DHCP bis zu 60 s)"
    if ! ifup "$IF" >>"$IFLOG" 2>&1; then
        log_error "ifup $IF ist fehlgeschlagen:"
        tail -n 15 "$IFLOG" | indent >&2
        ok=0
    fi
fi

# -----------------------------------------------------------------------------
# 5. Ergebnis prüfen
# -----------------------------------------------------------------------------
if ((ok)); then
    log_step "Prüfe Ergebnis"
    if [[ "$NET_MODE" == static ]]; then
        for _ in $(seq 1 10); do iface_ipv4 "$IF" | grep -qx "$NET_ADDRESS/$NET_PREFIX" && break; sleep 1; done
        if iface_ipv4 "$IF" | grep -qx "$NET_ADDRESS/$NET_PREFIX"; then
            log_ok "Adresse $NET_ADDRESS/$NET_PREFIX ist auf $IF aktiv."
        else
            log_error "Adresse $NET_ADDRESS/$NET_PREFIX ist nach ifup NICHT auf $IF vorhanden (aktuell: $(iface_ipv4 "$IF" | paste -sd ' '))."
            ok=0
        fi
    else
        for _ in $(seq 1 30); do [[ -n "$(iface_ipv4 "$IF")" ]] && break; sleep 1; done
        if [[ -n "$(iface_ipv4 "$IF")" ]]; then
            log_ok "Per DHCP erhalten: $(iface_ipv4 "$IF" | paste -sd ' ')"
        else
            log_error "Keine Adresse per DHCP erhalten."
            log_hint "Gibt es im Netz einen DHCP-Server? (Cloud Director: DHCP am Edge/Org-Netz aktiv?)"
            ok=0
        fi
    fi
fi

if ((ok == 0)); then
    if ((ROLLBACK == 0)); then
        fail "$EX_APPLY" "Anwenden fehlgeschlagen - KEIN Rollback (--no-rollback)." \
            "Alte Dateien liegen in $BACKUP_DIR" "Details: $IFLOG"
    fi
    log_step "Rollback auf vorherige Konfiguration"
    iface_down
    for f in network/interfaces resolv.conf hostname hosts; do
        [[ -e "$BACKUP_DIR/$f" ]] && cp -a "$BACKUP_DIR/$f" "$ETC/$f"
    done
    [[ -n "$OLD_HOSTNAME" ]] && hostname "$OLD_HOSTNAME"
    if ! grep -qE "^[[:space:]]*iface[[:space:]]+${IF}[[:space:]]" "$ETC/network/interfaces" 2>/dev/null; then
        log_ok "Alte Konfiguration wiederhergestellt - sie enthielt keinen Eintrag für $IF, das Interface bleibt unkonfiguriert."
    elif ifup "$IF" >>"$IFLOG" 2>&1; then
        log_ok "Alte Konfiguration wieder aktiv ($(iface_ipv4 "$IF" | paste -sd ' '))."
    else
        log_error "Auch die alte Konfiguration ließ sich nicht aktivieren:"
        tail -n 5 "$IFLOG" | indent >&2
        log_hint "Über die VM-Konsole anmelden und 'ifup $IF' bzw. 'journalctl -u networking' prüfen."
    fi
    fail "$EX_APPLY" "Neue Netzwerkkonfiguration konnte nicht angewendet werden (zurückgerollt)." \
        "Werte in $CONFIG prüfen (richtiges Netz/VLAN? Interface verbunden?)." \
        "ifup-Ausgabe: $IFLOG"
fi

# Erreichbarkeit: nur Warnungen, die Konfig selbst ist aktiv
if [[ "$NET_MODE" == static && -n "$NET_GATEWAY" ]]; then
    if ip -4 route show default | grep -q "via $NET_GATEWAY"; then
        log_ok "Default-Route über $NET_GATEWAY gesetzt."
    else
        log_warn "Default-Route über $NET_GATEWAY fehlt: $(ip -4 route show default)"
    fi
    if ping -c 2 -W 2 "$NET_GATEWAY" >/dev/null 2>&1; then
        log_ok "Gateway $NET_GATEWAY antwortet auf Ping."
    else
        log_warn "Gateway $NET_GATEWAY antwortet nicht auf Ping (Firewall blockt ICMP oder falsches Netz?)."
    fi
fi
if [[ "$NET_MODE" == dhcp || ${#NET_DNS[@]} -gt 0 ]]; then
    if timeout 6 getent ahostsv4 deb.debian.org >/dev/null 2>&1; then
        log_ok "DNS-Auflösung funktioniert."
    else
        log_warn "DNS-Auflösung (deb.debian.org) schlägt fehl - DNS-Server erreichbar? Internet nötig?"
    fi
fi

rm -f "$IFLOG"
echo
log_ok "Netzwerkkonfiguration angewendet: $IF = $(iface_ipv4 "$IF" | paste -sd ' ')"
[[ "$NET_MODE" == static ]] && log_info "Nächster Schritt für PXE: /root/pxe-setup.sh check"
exit "$EX_OK"
