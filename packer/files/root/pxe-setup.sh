#!/usr/bin/env bash
# =============================================================================
#  /root/pxe-setup.sh - PXE-Server (DHCP + TFTP via dnsmasq, HTTP via nginx)
#  für das Booten von TinyCore Linux auf leeren BIOS-VMs im selben Subnetz.
#
#  Konfig: /root/network.conf (eigene IP, MODE=static) + /root/pxe.conf
#
#  Exit-Codes: 0 ok | 1 Aufruf | 2 Konfigfehler | 3 Systemfehler
#              4 Dienste konnten nicht (korrekt) gestartet werden
# =============================================================================
set -uo pipefail

VMT_LIB_DIR="${VMT_LIB_DIR:-/usr/local/lib/vmtools}"
# shellcheck source=../usr/local/lib/vmtools/common.sh
if ! . "$VMT_LIB_DIR/common.sh" 2>/dev/null; then
    echo "[FEHLER] Bibliothek $VMT_LIB_DIR/common.sh fehlt - Image beschädigt?" >&2
    exit 3
fi

SELF=$(basename "$0")
NET_CONF=/root/network.conf
PXE_CONF=/root/pxe.conf
TFTP_ROOT="${VMT_TFTP_ROOT:-/srv/tftp}"
HTTP_ROOT="${VMT_HTTP_ROOT:-/srv/http}"
TC_ENV="${VMT_TC_ENV:-$VMT_LIB_DIR/tinycore.env}"
DNSMASQ_CONF=/etc/dnsmasq.d/pxe.conf
DNSMASQ_LOG=/var/log/dnsmasq-pxe.log
LEASE_FILE=/var/lib/misc/dnsmasq.leases
HTTP_LOG=/var/log/nginx/pxe-access.log
CHECKIN_LOG=/var/log/nginx/pxe-checkin.log
TFTP_FILES=(lpxelinux.0 ldlinux.c32 menu.c32 libutil.c32 libcom32.c32)
PXE_KEYS=(DHCP_RANGE_START DHCP_RANGE_END DHCP_LEASE_TIME DHCP_GATEWAY DHCP_DNS
          DHCP_DOMAIN DHCP_FOREIGN_CHECK TC_BOOT_ARGS PXE_MENU_TIMEOUT)
FORCE=0

usage() {
    cat <<EOF
Aufruf: $SELF <befehl> [Optionen]

Befehle:
  check          Konfiguration und Voraussetzungen prüfen (ändert nichts)
  enable         PXE-Dienste konfigurieren, starten und beim Boot aktivieren
  disable        PXE-Dienste stoppen und beim Boot deaktivieren
  status         Dienste, DHCP-Leases, TFTP/HTTP-Abrufe und TinyCore-Check-ins
  logs           Live-Logs von DHCP/TFTP, HTTP und Check-ins (Strg+C beendet)
  render DIR     nur Konfigdateien nach DIR erzeugen (Test/Ansicht)

Optionen:
  -n, --network-config DATEI   Standard: $NET_CONF
  -p, --pxe-config DATEI       Standard: $PXE_CONF
  -f, --force                  fremden DHCP-Server im Netz ignorieren
  -h, --help                   diese Hilfe
EOF
}

# -----------------------------------------------------------------------------
# Konfiguration laden + prüfen
# -----------------------------------------------------------------------------
lease_seconds() { # 1h -> 3600
    local v=$1 n u
    [[ "$v" == infinite ]] && { echo 999999999; return; }
    n=${v%[smhdw]}; u=${v#"$n"}
    case "$u" in
        ""|s) echo "$n" ;; m) echo $((n * 60)) ;; h) echo $((n * 3600)) ;;
        d) echo $((n * 86400)) ;; w) echo $((n * 604800)) ;;
    esac
}

load_pxe_config() {
    parse_config "$PXE_CONF" "${PXE_KEYS[@]}" || return 1

    PXE_START=${CFG[DHCP_RANGE_START]:-}
    PXE_END=${CFG[DHCP_RANGE_END]:-}
    PXE_LEASE=${CFG[DHCP_LEASE_TIME]:-1h}
    PXE_FOREIGN_CHECK=${CFG[DHCP_FOREIGN_CHECK]:-yes}
    PXE_TC_ARGS=${CFG[TC_BOOT_ARGS]:-}
    PXE_TIMEOUT=${CFG[PXE_MENU_TIMEOUT]:-50}

    local net_ok=0
    [[ "$NET_MODE" == static && -n "$NET_ADDRESS" && -n "$NET_PREFIX" ]] &&
        ip_valid "$NET_ADDRESS" && prefix_valid "$NET_PREFIX" && net_ok=1

    local k ok_start=0 ok_end=0
    for k in DHCP_RANGE_START DHCP_RANGE_END; do
        local v=${CFG[$k]:-}
        if [[ -z "$v" ]]; then
            cfg_err "$k" "fehlt (Pflicht)."
        elif ! ip_valid "$v"; then
            cfg_err "$k" "'$v' ist keine gültige IPv4-Adresse."
        elif ((net_ok)) && ! in_subnet "$v" "$NET_ADDRESS" "$NET_PREFIX"; then
            cfg_err "$k" "$v liegt nicht im Subnetz $(int_to_ip "$(network_int "$NET_ADDRESS" "$NET_PREFIX")")/$NET_PREFIX dieses Servers (ADDRESS=$NET_ADDRESS)."
        else
            [[ $k == DHCP_RANGE_START ]] && ok_start=1 || ok_end=1
        fi
    done

    if ((ok_start && ok_end && net_ok)); then
        local s e n b a
        s=$(ip_to_int "$PXE_START"); e=$(ip_to_int "$PXE_END")
        n=$(network_int "$NET_ADDRESS" "$NET_PREFIX"); b=$(broadcast_int "$NET_ADDRESS" "$NET_PREFIX")
        a=$(ip_to_int "$NET_ADDRESS")
        if ((s > e)); then
            cfg_err DHCP_RANGE_END "$PXE_END liegt vor DHCP_RANGE_START=$PXE_START (vertauscht?)."
        else
            ((s == n)) && cfg_err DHCP_RANGE_START "$PXE_START ist die Netzadresse."
            ((e == b)) && cfg_err DHCP_RANGE_END "$PXE_END ist die Broadcast-Adresse."
            ((a >= s && a <= e)) && cfg_err DHCP_RANGE_START "Der Bereich $PXE_START-$PXE_END enthält die eigene Adresse $NET_ADDRESS."
            if [[ -n "$NET_GATEWAY" ]] && ip_valid "$NET_GATEWAY"; then
                local g
                g=$(ip_to_int "$NET_GATEWAY")
                ((g >= s && g <= e)) && cfg_err DHCP_RANGE_START "Der Bereich $PXE_START-$PXE_END enthält das Gateway $NET_GATEWAY."
            fi
            PXE_RANGE_SIZE=$((e - s + 1))
        fi
    fi

    if [[ ! "$PXE_LEASE" =~ ^([0-9]+[smhdw]?|infinite)$ ]]; then
        cfg_err DHCP_LEASE_TIME "'$PXE_LEASE' ist ungültig (Beispiele: 30m, 1h, 1d, infinite)."
    elif (($(lease_seconds "$PXE_LEASE") < 120)); then
        cfg_err DHCP_LEASE_TIME "'$PXE_LEASE' ist zu kurz - Minimum ist 2m."
    fi

    # Gateway für Clients
    local gw=${CFG[DHCP_GATEWAY]:-}
    case "$gw" in
        "")   PXE_GATEWAY=$NET_GATEWAY ;;
        none) PXE_GATEWAY="" ;;
        *)    PXE_GATEWAY=$gw
              if ! ip_valid "$gw"; then
                  cfg_err DHCP_GATEWAY "'$gw' ist keine gültige IPv4-Adresse (oder leer / none)."
              elif ((net_ok)) && ! in_subnet "$gw" "$NET_ADDRESS" "$NET_PREFIX"; then
                  cfg_err DHCP_GATEWAY "$gw liegt nicht im Client-Subnetz - Clients könnten es nicht erreichen."
              fi ;;
    esac

    # DNS für Clients
    local dns=${CFG[DHCP_DNS]:-} d
    PXE_DNS=()
    case "$dns" in
        "")   PXE_DNS=("${NET_DNS[@]}") ;;
        none) ;;
        *)    split_list "$dns" PXE_DNS
              for d in "${PXE_DNS[@]}"; do ip_valid "$d" || cfg_err DHCP_DNS "'$d' ist keine gültige IPv4-Adresse."; done ;;
    esac

    local dom=${CFG[DHCP_DOMAIN]:-}
    case "$dom" in
        "")   PXE_DOMAIN=$NET_DOMAIN ;;
        none) PXE_DOMAIN="" ;;
        *)    PXE_DOMAIN=$dom
              domain_valid "$dom" || cfg_err DHCP_DOMAIN "'$dom' ist kein gültiger Domainname." ;;
    esac

    [[ "$PXE_FOREIGN_CHECK" =~ ^(yes|no)$ ]] || cfg_err DHCP_FOREIGN_CHECK "'$PXE_FOREIGN_CHECK' ist ungültig - yes oder no."
    [[ "$PXE_TC_ARGS" =~ ^[A-Za-z0-9\ =,._:/+-]*$ ]] ||
        cfg_err TC_BOOT_ARGS "enthält unerlaubte Zeichen (erlaubt: Buchstaben, Ziffern, Leerzeichen und = , . _ : / + -)."
    if [[ ! "$PXE_TIMEOUT" =~ ^[0-9]+$ ]] || ((10#$PXE_TIMEOUT > 6000)); then
        cfg_err PXE_MENU_TIMEOUT "'$PXE_TIMEOUT' ist ungültig - Zahl 0..6000 (Zehntelsekunden)."
    fi
    return 0
}

load_tc_env() {
    parse_config "$TC_ENV" TC_VERSION TC_ARCH TC_KERNEL TC_INITRD TC_EXTRA TC_KERNEL_VERSION TC_BUILD_DATE ||
        { config_error "TinyCore-Metadaten fehlen ($TC_ENV) - wurde das Image vollständig gebaut?"; return 1; }
    TC_VERSION=${CFG[TC_VERSION]:-?}; TC_ARCH=${CFG[TC_ARCH]:-?}
    TC_KERNEL=${CFG[TC_KERNEL]:-}; TC_INITRD=${CFG[TC_INITRD]:-}; TC_EXTRA=${CFG[TC_EXTRA]:-}
    TC_KERNEL_VERSION=${CFG[TC_KERNEL_VERSION]:-?}
    [[ -n "$TC_KERNEL" && -n "$TC_INITRD" && -n "$TC_EXTRA" ]] ||
        config_error "$TC_ENV: TC_KERNEL/TC_INITRD/TC_EXTRA fehlen."
}

# Lädt alles; bricht bei Konfigfehlern mit Exit 2 ab.
load_all() {
    log_step "Prüfe Konfiguration"
    load_network_config "$NET_CONF"
    if [[ "$NET_MODE" == dhcp ]]; then
        config_error "$NET_CONF: MODE=dhcp - ein PXE-/DHCP-Server braucht eine feste Adresse. Bitte MODE=static setzen und /root/apply-network.sh ausführen."
    fi
    local -a net_dns=("${NET_DNS[@]}")
    load_pxe_config
    NET_DNS=("${net_dns[@]}")
    load_tc_env
    report_config_errors || fail "$EX_CONFIG" "Konfiguration fehlerhaft - es wurde NICHTS geändert." \
        "Dateien korrigieren: nano $NET_CONF / nano $PXE_CONF"
    log_ok "Konfiguration gültig: Server $NET_ADDRESS/$NET_PREFIX, DHCP $PXE_START - $PXE_END (${PXE_RANGE_SIZE:-?} Adressen), Lease $PXE_LEASE"
    log_info "Clients bekommen: Gateway ${PXE_GATEWAY:-<keins>}, DNS ${PXE_DNS[*]:-<keine>}, Domain ${PXE_DOMAIN:-<keine>}"
    log_info "TinyCore $TC_VERSION ($TC_ARCH, Kernel $TC_KERNEL_VERSION)"
}

# -----------------------------------------------------------------------------
# Laufzeit-Checks (Interface, Adresse aktiv, Dateien vorhanden)
# -----------------------------------------------------------------------------
runtime_checks() {
    log_step "Prüfe System"
    resolve_interface "$NET_IFACE"
    IF=$RESOLVED_IFACE

    if [[ "$VMT_TEST_MODE" != 1 ]]; then
        if ! iface_ipv4 "$IF" | grep -qx "$NET_ADDRESS/$NET_PREFIX"; then
            fail "$EX_SYSTEM" "Die Adresse $NET_ADDRESS/$NET_PREFIX aus $NET_CONF ist auf $IF nicht aktiv (aktuell: $(iface_ipv4 "$IF" | paste -sd ' '))." \
                "Zuerst die Netzkonfig anwenden: /root/apply-network.sh"
        fi
        log_ok "Interface $IF hat $NET_ADDRESS/$NET_PREFIX."
        [[ "$(cat "$VMT_SYSFS/class/net/$IF/carrier" 2>/dev/null)" == 0 ]] &&
            log_warn "Interface $IF hat keinen Link - vNIC in vCenter/Cloud Director verbunden?"
    fi

    local f missing=()
    for f in "${TFTP_FILES[@]}"; do [[ -s "$TFTP_ROOT/$f" ]] || missing+=("$TFTP_ROOT/$f"); done
    for f in "$TC_KERNEL" "$TC_INITRD" "$TC_EXTRA"; do [[ -s "$HTTP_ROOT/tinycore/$f" ]] || missing+=("$HTTP_ROOT/tinycore/$f"); done
    if ((${#missing[@]})); then
        fail "$EX_SYSTEM" "Boot-Dateien fehlen: ${missing[*]}" \
            "Das Image wurde nicht vollständig gebaut (Packer-Script 30-tinycore.sh)."
    fi
    log_ok "Boot-Dateien vorhanden (pxelinux + TinyCore)."

    if [[ "$VMT_TEST_MODE" != 1 ]]; then
        require_cmd dnsmasq nginx systemctl ss curl
    fi
}

# Sucht per DHCPDISCOVER nach fremden DHCP-Servern. Rückgabe 1 = gefunden.
FOREIGN_DHCP=""
foreign_dhcp_check() {
    FOREIGN_DHCP=""
    if [[ "$PXE_FOREIGN_CHECK" == no ]]; then
        log_info "Suche nach fremden DHCP-Servern abgeschaltet (DHCP_FOREIGN_CHECK=no)."
        return 0
    fi
    if [[ "$VMT_TEST_MODE" == 1 ]] || ! command -v nmap >/dev/null; then
        log_warn "nmap fehlt - Suche nach fremden DHCP-Servern übersprungen."
        return 0
    fi
    log_info "Suche nach fremden DHCP-Servern auf $IF (ca. 10 s) ..."
    local out
    out=$(timeout 40 nmap -n -e "$IF" --script broadcast-dhcp-discover \
        --script-args broadcast-dhcp-discover.timeout=8 2>&1)
    FOREIGN_DHCP=$(grep -oE 'Server Identifier: [0-9.]+' <<<"$out" | awk '{print $3}' | sort -u | grep -vxF "$NET_ADDRESS" | paste -sd ' ')
    if [[ -n "$FOREIGN_DHCP" ]]; then
        log_error "Fremde(r) DHCP-Server im Netz gefunden: $FOREIGN_DHCP"
        log_hint "Zwei DHCP-Server im selben Segment: PXE-Clients nehmen das schnellste Angebot -> Test unzuverlässig."
        log_hint "Cloud Director: DHCP für dieses Org-VDC-Netz (Edge Gateway / Netzwerk -> IP-Management -> DHCP) deaktivieren."
        log_hint "Ignorieren mit: $SELF enable --force   (oder DHCP_FOREIGN_CHECK=no in $PXE_CONF)"
        return 1
    fi
    log_ok "Kein fremder DHCP-Server gefunden."
    return 0
}

# -----------------------------------------------------------------------------
# Konfigdateien erzeugen
# -----------------------------------------------------------------------------
render_dnsmasq() {
    local mask
    mask=$(prefix_to_mask "$NET_PREFIX")
    cat <<EOF
# ERZEUGT von /root/pxe-setup.sh am $(date '+%F %T')
# Quelle: $NET_CONF + $PXE_CONF - nicht von Hand bearbeiten.

# Kein DNS-Server, nur DHCP + TFTP
port=0
interface=$IF
bind-interfaces

# --- DHCP ---
dhcp-authoritative
dhcp-range=$PXE_START,$PXE_END,$mask,$PXE_LEASE
dhcp-leasefile=$LEASE_FILE
EOF
    if [[ -n "$PXE_GATEWAY" ]]; then echo "dhcp-option=option:router,$PXE_GATEWAY"; else echo "dhcp-option=option:router"; fi
    if ((${#PXE_DNS[@]})); then
        local IFS=,
        echo "dhcp-option=option:dns-server,${PXE_DNS[*]}"
    else
        echo "dhcp-option=option:dns-server"
    fi
    [[ -n "$PXE_DOMAIN" ]] && echo "dhcp-option=option:domain-name,$PXE_DOMAIN"
    cat <<EOF

# --- PXE (nur BIOS-Clients, Client-Architektur 0) ---
dhcp-match=set:bios,option:client-arch,0
dhcp-match=set:efi,option:client-arch,7
dhcp-match=set:efi,option:client-arch,9
dhcp-boot=tag:bios,lpxelinux.0

# --- TFTP ---
enable-tftp
tftp-root=$TFTP_ROOT

# --- Logging ---
log-dhcp
log-facility=$DNSMASQ_LOG
EOF
}

render_pxelinux() {
    local base="http://$NET_ADDRESS/tinycore"
    echo "# ERZEUGT von /root/pxe-setup.sh am $(date '+%F %T') - nicht von Hand bearbeiten."
    if ((10#$PXE_TIMEOUT == 0)); then
        echo "DEFAULT tinycore"
        echo "PROMPT 0"
    else
        echo "DEFAULT menu.c32"
        echo "PROMPT 0"
        echo "TIMEOUT $((10#$PXE_TIMEOUT))"
        echo "ONTIMEOUT tinycore"
    fi
    cat <<EOF
MENU TITLE PXE-Test-Server $NET_ADDRESS
LABEL tinycore
  MENU LABEL ^TinyCore Linux $TC_VERSION ($TC_ARCH) - Live, Netz per DHCP
  MENU DEFAULT
  KERNEL $base/$TC_KERNEL
  INITRD $base/$TC_INITRD,$base/$TC_EXTRA
  APPEND pxeserver=$NET_ADDRESS $PXE_TC_ARGS
LABEL local
  MENU LABEL Von ^lokaler Festplatte booten
  LOCALBOOT 0
EOF
}

render_to() { # render_to DIR
    local dir=$1
    mkdir -p "$dir/pxelinux.cfg" || fail "$EX_SYSTEM" "Kann $dir nicht anlegen."
    render_dnsmasq >"$dir/dnsmasq-pxe.conf"
    render_pxelinux >"$dir/pxelinux.cfg/default"
}

dnsmasq_test() { # dnsmasq_test DATEI
    command -v dnsmasq >/dev/null || { log_warn "dnsmasq nicht installiert - Syntaxtest übersprungen."; return 0; }
    local out
    if ! out=$(dnsmasq --test --conf-file="$1" 2>&1); then
        log_error "dnsmasq lehnt die erzeugte Konfiguration ab:"
        indent <<<"$out" >&2
        return 1
    fi
    log_ok "dnsmasq-Konfiguration syntaktisch korrekt."
}

# -----------------------------------------------------------------------------
# Befehle
# -----------------------------------------------------------------------------
cmd_check() {
    load_all
    runtime_checks
    local rc=0 tmp
    foreign_dhcp_check || rc=$EX_CONFIG
    tmp=$(mktemp -d)
    render_to "$tmp"
    dnsmasq_test "$tmp/dnsmasq-pxe.conf" || rc=$EX_CONFIG
    rm -rf "$tmp"
    if [[ "$VMT_TEST_MODE" != 1 ]] && systemctl is-active -q dnsmasq 2>/dev/null; then
        log_info "PXE-Dienste laufen bereits (Änderungen übernehmen mit: $SELF enable)."
    fi
    echo
    if ((rc == 0)); then
        log_ok "Alles bereit. Aktivieren mit: $SELF enable"
    else
        log_error "Check mit Problemen beendet (siehe oben)."
    fi
    return "$rc"
}

cmd_render() {
    local dir=${1:-}
    [[ -n "$dir" ]] || fail "$EX_USAGE" "render braucht ein Zielverzeichnis: $SELF render /tmp/pxe-preview"
    load_all
    resolve_interface "$NET_IFACE"
    IF=$RESOLVED_IFACE
    render_to "$dir"
    dnsmasq_test "$dir/dnsmasq-pxe.conf" || exit "$EX_CONFIG"
    log_ok "Konfiguration erzeugt in $dir (dnsmasq-pxe.conf, pxelinux.cfg/default) - nichts aktiviert."
}

stop_services() { systemctl disable --now dnsmasq nginx >/dev/null 2>&1 || true; }

service_fail() { # service_fail DIENST
    log_error "Dienst $1 läuft nicht. Letzte Log-Zeilen:"
    journalctl -u "$1" -n 15 --no-pager 2>&1 | indent >&2
    log_info "Stoppe PXE-Dienste wieder, damit kein halb konfigurierter DHCP-Server läuft."
    stop_services
    exit "$EX_APPLY"
}

cmd_enable() {
    require_root
    VMT_LOG_FILE=/var/log/pxe-setup.log
    _log_file INFO "----- $SELF enable -----"
    load_all
    runtime_checks

    if ! foreign_dhcp_check; then
        if ((FORCE)); then
            log_warn "--force: fremder DHCP-Server wird ignoriert."
        else
            fail "$EX_CONFIG" "Abbruch wegen fremdem DHCP-Server - es wurde NICHTS geändert."
        fi
    fi

    log_step "Schreibe Konfiguration"
    local tmp
    tmp=$(mktemp -d)
    render_to "$tmp"
    dnsmasq_test "$tmp/dnsmasq-pxe.conf" || { rm -rf "$tmp"; exit "$EX_CONFIG"; }
    if ! { install -D -m 0644 "$tmp/dnsmasq-pxe.conf" "$DNSMASQ_CONF" &&
           install -D -m 0644 "$tmp/pxelinux.cfg/default" "$TFTP_ROOT/pxelinux.cfg/default"; }; then
        fail "$EX_SYSTEM" "Konnte Konfiguration nicht schreiben ($DNSMASQ_CONF, $TFTP_ROOT/pxelinux.cfg/default)."
    fi
    rm -rf "$tmp"
    log_ok "$DNSMASQ_CONF"
    log_ok "$TFTP_ROOT/pxelinux.cfg/default"

    # dnsmasq läuft als Benutzer 'dnsmasq' und muss in sein Log schreiben dürfen
    touch "$DNSMASQ_LOG" && chown dnsmasq "$DNSMASQ_LOG" 2>/dev/null
    chmod -R a+rX "$TFTP_ROOT" "$HTTP_ROOT"

    local out
    if ! out=$(nginx -t 2>&1); then
        log_error "nginx-Konfiguration fehlerhaft:"; indent <<<"$out" >&2
        exit "$EX_SYSTEM"
    fi

    log_step "Starte Dienste"
    systemctl enable nginx dnsmasq >/dev/null 2>&1 || log_warn "systemctl enable fehlgeschlagen - Dienste starten evtl. nach Reboot nicht automatisch."
    systemctl restart nginx || service_fail nginx
    systemctl restart dnsmasq || service_fail dnsmasq
    sleep 1
    systemctl is-active -q nginx || service_fail nginx
    systemctl is-active -q dnsmasq || service_fail dnsmasq
    log_ok "nginx und dnsmasq laufen (und starten nach einem Reboot automatisch)."

    log_step "Selbsttest"
    local rc=0 x
    local proto port name
    for x in udp:67:DHCP udp:69:TFTP tcp:80:HTTP; do
        IFS=: read -r proto port name <<<"$x"
        if ss -Hln --"$proto" "sport = :$port" | grep -q .; then
            log_ok "$name lauscht auf $proto/$port."
        else
            log_error "Niemand lauscht auf $proto/$port ($name)."; rc=1
        fi
    done
    if curl -fsS -o /dev/null --max-time 10 "tftp://$NET_ADDRESS/lpxelinux.0" 2>/dev/null; then
        log_ok "TFTP-Abruf von lpxelinux.0 funktioniert."
    else
        log_error "TFTP-Abruf tftp://$NET_ADDRESS/lpxelinux.0 fehlgeschlagen."; rc=1
    fi
    if curl -fsS -o /dev/null --max-time 10 "tftp://$NET_ADDRESS/pxelinux.cfg/default" 2>/dev/null; then
        log_ok "TFTP-Abruf des PXE-Menüs funktioniert."
    else
        log_error "TFTP-Abruf tftp://$NET_ADDRESS/pxelinux.cfg/default fehlgeschlagen."; rc=1
    fi
    local f
    for f in "$TC_KERNEL" "$TC_INITRD" "$TC_EXTRA"; do
        if curl -fsS -o /dev/null --max-time 20 "http://$NET_ADDRESS/tinycore/$f"; then
            log_ok "HTTP-Abruf von /tinycore/$f funktioniert."
        else
            log_error "HTTP-Abruf http://$NET_ADDRESS/tinycore/$f fehlgeschlagen."; rc=1
        fi
    done
    if ((rc)); then
        log_hint "Logs: journalctl -u dnsmasq -u nginx; $DNSMASQ_LOG"
        fail "$EX_APPLY" "Selbsttest fehlgeschlagen - Dienste laufen, funktionieren aber nicht vollständig."
    fi

    cat <<EOF

${C_GREEN}PXE-Server ist aktiv.${C_RESET}
  DHCP  : $PXE_START - $PXE_END auf $IF ($NET_ADDRESS)
  TFTP  : tftp://$NET_ADDRESS/lpxelinux.0
  HTTP  : http://$NET_ADDRESS/tinycore/

So testest du:
  1. Leere VM im selben Netz anlegen: Firmware BIOS, keine Disk nötig,
     >= 512 MB RAM, NIC vmxnet3 oder E1000, Bootreihenfolge 'Netzwerk'.
  2. VM einschalten -> PXE-Menü -> TinyCore bootet und holt sich per DHCP
     eine Adresse aus $PXE_START - $PXE_END.
  3. Auf der Konsole der Test-VM erscheint 'PXE-TEST: ERFOLG' mit IP/GW/DNS,
     hier siehst du den Check-in mit:   $SELF status
  Live mitlesen:                        $SELF logs
EOF
}

cmd_disable() {
    require_root
    VMT_LOG_FILE=/var/log/pxe-setup.log
    systemctl disable --now dnsmasq nginx >/dev/null 2>&1
    if systemctl is-active -q dnsmasq || systemctl is-active -q nginx; then
        fail "$EX_SYSTEM" "Dienste konnten nicht gestoppt werden." "systemctl status dnsmasq nginx"
    fi
    log_ok "PXE-Dienste (dnsmasq, nginx) gestoppt und beim Boot deaktiviert."
}

# qparam NAME QUERYSTRING -> Wert (URL-dekodiert für : und ,)
qparam() {
    local v
    v=$(sed -n "s/^\(.*&\)\{0,1\}$1=\([^&]*\).*/\2/p" <<<"$2")
    v=${v//%3A/:}; v=${v//%3a/:}; v=${v//%2C/,}; v=${v//%2c/,}
    printf '%s' "$v"
}

cmd_status() {
    local s
    log_step "Dienste"
    for s in dnsmasq nginx; do
        printf '  %-8s %-10s (beim Boot: %s)\n' "$s" "$(systemctl is-active "$s" 2>/dev/null)" "$(systemctl is-enabled "$s" 2>/dev/null)"
    done
    if [[ -f "$DNSMASQ_CONF" ]]; then
        printf '  %s\n' "$(grep -E '^(interface|dhcp-range)=' "$DNSMASQ_CONF" | paste -sd ' ')"
    else
        echo "  (noch nie aktiviert - $SELF enable)"
    fi

    log_step "DHCP-Leases ($LEASE_FILE)"
    if [[ -s "$LEASE_FILE" ]]; then
        printf '  %-19s %-17s %-15s %s\n' "LÄUFT AB" "MAC" "IP" "HOSTNAME"
        while read -r exp mac ip host _; do
            printf '  %-19s %-17s %-15s %s\n' "$(date -d "@$exp" '+%F %T' 2>/dev/null || echo "$exp")" "$mac" "$ip" "$host"
        done <"$LEASE_FILE"
    else
        echo "  keine"
    fi

    log_step "Letzte PXE/TFTP-Abrufe ($DNSMASQ_LOG)"
    if [[ -s "$DNSMASQ_LOG" ]]; then
        # "file pxelinux.cfg/<mac|ip> not found" ist normales pxelinux-Suchverhalten -> ausblenden
        grep -E 'sent .* to |failed sending|file .* not found|DHCPACK' "$DNSMASQ_LOG" |
            grep -v 'file .*pxelinux\.cfg/.* not found' | tail -n 10 | sed 's/^/  /'
        grep -q 'tags: .*efi' "$DNSMASQ_LOG" &&
            log_warn "Es haben EFI-Clients angefragt - dieser Server bootet nur BIOS-VMs (Firmware der Test-VM auf BIOS stellen)."
    else
        echo "  keine"
    fi

    log_step "HTTP-Downloads TinyCore ($HTTP_LOG)"
    if [[ -s "$HTTP_LOG" ]]; then
        grep '/tinycore/' "$HTTP_LOG" | tail -n 6 | awk '{print "  " $1, $4"]", $7, $9}'
    else
        echo "  keine"
    fi

    log_step "TinyCore-Check-ins ($CHECKIN_LOG)"
    if [[ -s "$CHECKIN_LOG" ]]; then
        printf '  %-21s %-15s %-17s %-15s %s\n' "ZEIT" "IP" "MAC" "GATEWAY" "DNS"
        grep -o '^[^ ]* .*"GET /checkin?[^ ]*' "$CHECKIN_LOG" | tail -n 20 | while read -r line; do
            local q t
            q=${line##*/checkin?}
            t=$(sed -n 's/.*\[\([^ ]*\).*/\1/p' <<<"$line")
            printf '  %-21s %-15s %-17s %-15s %s\n' "$t" "$(qparam ip "$q")" "$(qparam mac "$q")" \
                "$(qparam gw "$q")" "$(qparam dns "$q")"
        done
    else
        echo "  noch keine - TinyCore meldet sich nach dem Boot per HTTP hier an."
    fi
}

cmd_logs() {
    local f files=()
    for f in "$DNSMASQ_LOG" "$HTTP_LOG" "$CHECKIN_LOG"; do [[ -e "$f" ]] && files+=("$f"); done
    ((${#files[@]})) || fail "$EX_SYSTEM" "Noch keine Logs vorhanden - wurde '$SELF enable' ausgeführt?"
    log_info "Strg+C beendet. Logs: ${files[*]}"
    exec tail -n 20 -F "${files[@]}"
}

# -----------------------------------------------------------------------------
CMD=""
ARGS=()
while (($#)); do
    case "$1" in
        -n|--network-config) [[ $# -ge 2 ]] || fail "$EX_USAGE" "$1 braucht einen Dateinamen."; NET_CONF=$2; shift ;;
        -p|--pxe-config)     [[ $# -ge 2 ]] || fail "$EX_USAGE" "$1 braucht einen Dateinamen."; PXE_CONF=$2; shift ;;
        -f|--force)          FORCE=1 ;;
        -h|--help)           usage; exit 0 ;;
        -*)                  log_error "Unbekannte Option: $1"; usage >&2; exit "$EX_USAGE" ;;
        *)                   if [[ -z "$CMD" ]]; then CMD=$1; else ARGS+=("$1"); fi ;;
    esac
    shift
done

case "$CMD" in
    check)   cmd_check ;;
    enable)  cmd_enable ;;
    disable) cmd_disable ;;
    status)  cmd_status ;;
    logs)    cmd_logs ;;
    render)  cmd_render "${ARGS[@]}" ;;
    "")      usage; exit "$EX_USAGE" ;;
    *)       log_error "Unbekannter Befehl: $CMD"; usage >&2; exit "$EX_USAGE" ;;
esac
