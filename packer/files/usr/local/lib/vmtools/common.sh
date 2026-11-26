# shellcheck shell=bash
# -----------------------------------------------------------------------------
# common.sh - gemeinsame Funktionen für /root/apply-network.sh und
#             /root/pxe-setup.sh (Logging, Konfig-Parser, IPv4-Validierung).
#
# Wird gesourced, nicht direkt ausgeführt.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2034 # Variablen werden von den aufrufenden Scripts genutzt
# Exit-Codes (für beide Scripts gleich)
EX_OK=0        # alles gut
EX_USAGE=1     # falscher Aufruf
EX_CONFIG=2    # Fehler in einer Konfigurationsdatei
EX_SYSTEM=3    # Problem mit dem System (fehlende Datei, kein root, Dienst ...)
EX_APPLY=4     # Anwenden fehlgeschlagen (ggf. zurückgerollt)

# Überschreibbar für Tests
VMT_LIB_DIR="${VMT_LIB_DIR:-/usr/local/lib/vmtools}"
VMT_SYSFS="${VMT_SYSFS:-/sys}"
VMT_TEST_MODE="${VMT_TEST_MODE:-0}"
VMT_LOG_FILE="${VMT_LOG_FILE:-}"

# --------------------------------------------------------------------------
# Ausgabe / Logging
# --------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RED=$'\e[1;31m'; C_GREEN=$'\e[1;32m'; C_YELLOW=$'\e[1;33m'
    C_BLUE=$'\e[1;34m'; C_DIM=$'\e[2m'; C_RESET=$'\e[0m'
else
    C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_DIM=''; C_RESET=''
fi

_log_file() {
    [[ -n "$VMT_LOG_FILE" ]] || return 0
    printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >>"$VMT_LOG_FILE" 2>/dev/null || true
}

# Schreibfehler (z.B. abgerissene SSH-Sitzung) dürfen das Script nie abbrechen.
log_info()  { printf '%s[INFO]%s   %s\n' "$C_BLUE"   "$C_RESET" "$*" 2>/dev/null || true; _log_file INFO  "$*"; }
log_ok()    { printf '%s[ OK ]%s   %s\n' "$C_GREEN"  "$C_RESET" "$*" 2>/dev/null || true; _log_file OK    "$*"; }
log_warn()  { printf '%s[WARN]%s   %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2 2>/dev/null || true; _log_file WARN  "$*"; }
log_error() { printf '%s[FEHLER]%s %s\n' "$C_RED"    "$C_RESET" "$*" >&2 2>/dev/null || true; _log_file ERROR "$*"; }
log_hint()  { printf '         %s-> %s%s\n' "$C_DIM" "$*" "$C_RESET" >&2 2>/dev/null || true; _log_file HINT  "$*"; }
indent()    { sed 's/^/         | /'; }
log_step()  { printf '\n%s==> %s%s\n' "$C_BLUE" "$*" "$C_RESET" 2>/dev/null || true; _log_file STEP  "$*"; }

# fail EXITCODE "Meldung" ["Hinweis" ...]
fail() {
    local code=$1 msg=$2 h
    shift 2
    log_error "$msg"
    for h in "$@"; do log_hint "$h"; done
    exit "$code"
}

require_root() {
    [[ "$VMT_TEST_MODE" == 1 ]] && return 0
    [[ $EUID -eq 0 ]] || fail "$EX_SYSTEM" "Dieses Script muss als root laufen." \
        "Als root anmelden (die VM hat keinen anderen Benutzer)."
}

require_cmd() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || fail "$EX_SYSTEM" "Benötigtes Programm '$c' nicht gefunden." \
            "Image unvollständig? 'apt-get install' für das passende Paket ausführen."
    done
}

# --------------------------------------------------------------------------
# Konfig-Parser: KEY=WERT, Kommentare mit '#', Werte mit Leerzeichen in "..."
# Die Datei wird NICHT gesourced - es wird kein Code ausgeführt.
#
#   parse_config DATEI KEY1 KEY2 ...
# Ergebnis: assoziative Arrays CFG[KEY]=WERT und CFG_LINE[KEY]=Zeilennummer.
# Fehler landen in CONFIG_ERRORS (siehe report_config_errors).
# --------------------------------------------------------------------------
declare -gA CFG=() CFG_LINE=()
declare -ga CONFIG_ERRORS=() CONFIG_WARNINGS=()
CFG_FILE=""

config_error()   { CONFIG_ERRORS+=("$1"); }
config_warning() { CONFIG_WARNINGS+=("$1"); }

# Fehler zu einem bestimmten Schlüssel (mit Zeilennummer, falls vorhanden)
cfg_err() {
    local key=$1 msg=$2 line=${CFG_LINE[$1]:-}
    if [[ -n "$line" ]]; then
        config_error "$CFG_FILE:$line: $key: $msg"
    else
        config_error "$CFG_FILE: $key: $msg"
    fi
}
cfg_warn() {
    local key=$1 msg=$2 line=${CFG_LINE[$1]:-}
    if [[ -n "$line" ]]; then
        config_warning "$CFG_FILE:$line: $key: $msg"
    else
        config_warning "$CFG_FILE: $key: $msg"
    fi
}

_trim() {
    local s=$1
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

parse_config() {
    local file=$1
    shift
    local -A allowed=()
    local k
    for k in "$@"; do allowed[$k]=1; done

    CFG=(); CFG_LINE=(); CFG_FILE=$file

    if [[ ! -e "$file" ]]; then
        config_error "$file: Datei existiert nicht."
        return 1
    fi
    if [[ ! -r "$file" ]]; then
        config_error "$file: Datei ist nicht lesbar (Rechte?)."
        return 1
    fi

    local lineno=0 line key rest val
    local re_kv='^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$'
    local re_dq='^"([^"]*)"[[:space:]]*(#.*)?$'
    local re_sq="^'([^']*)'[[:space:]]*(#.*)?\$"
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line=${line%$'\r'}                       # Windows-Zeilenenden tolerieren
        [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue

        if [[ ! "$line" =~ $re_kv ]]; then
            config_error "$file:$lineno: Ungültige Zeile (erwartet SCHLÜSSEL=WERT): '$line'"
            continue
        fi
        key=${BASH_REMATCH[1]}
        rest=$(_trim "${BASH_REMATCH[2]}")

        if [[ -z "${allowed[$key]:-}" ]]; then
            if [[ -n "${allowed[${key^^}]:-}" ]]; then
                config_error "$file:$lineno: Unbekannter Schlüssel '$key' - Schlüssel bitte GROSS schreiben: '${key^^}'."
            else
                config_error "$file:$lineno: Unbekannter Schlüssel '$key'. Erlaubt sind: $*"
            fi
            continue
        fi

        if [[ "$rest" =~ $re_dq ]] || [[ "$rest" =~ $re_sq ]]; then
            val=${BASH_REMATCH[1]}
        elif [[ "$rest" == \"* || "$rest" == \'* ]]; then
            config_error "$file:$lineno: $key: Anführungszeichen nicht geschlossen: $rest"
            continue
        else
            val=$(_trim "${rest%%#*}")
            if [[ "$val" =~ [[:space:]] ]]; then
                config_error "$file:$lineno: $key: Wert enthält Leerzeichen - bitte in Anführungszeichen setzen: $key=\"$val\""
                continue
            fi
        fi

        if [[ -n "${CFG_LINE[$key]:-}" ]]; then
            config_error "$file:$lineno: $key ist doppelt definiert (bereits in Zeile ${CFG_LINE[$key]})."
            continue
        fi
        CFG[$key]=$val
        CFG_LINE[$key]=$lineno
    done <"$file"
    return 0
}

# Gibt gesammelte Warnungen/Fehler aus. Rückgabe 1, wenn Fehler vorhanden.
report_config_errors() {
    local w e
    for w in "${CONFIG_WARNINGS[@]}"; do log_warn "$w"; done
    CONFIG_WARNINGS=()
    if ((${#CONFIG_ERRORS[@]} > 0)); then
        log_error "${#CONFIG_ERRORS[@]} Fehler in der Konfiguration:"
        for e in "${CONFIG_ERRORS[@]}"; do
            printf '         %s- %s%s\n' "$C_RED" "$e" "$C_RESET" >&2 2>/dev/null || true
            _log_file ERROR "  $e"
        done
        CONFIG_ERRORS=()
        return 1
    fi
    return 0
}

# --------------------------------------------------------------------------
# IPv4-Helfer
# --------------------------------------------------------------------------
# Gültige IPv4-Adresse in Punktnotation, ohne führende Nullen
ip_valid() {
    local ip=$1 o
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        [[ "$o" =~ ^(0|[1-9][0-9]*)$ ]] || return 1
        ((10#$o <= 255)) || return 1
    done
    return 0
}

ip_to_int() {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    echo $(((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d))
}

int_to_ip() {
    local n=$1
    echo "$(((n >> 24) & 255)).$(((n >> 16) & 255)).$(((n >> 8) & 255)).$((n & 255))"
}

prefix_valid() { [[ "$1" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; }

prefix_to_mask_int() { echo $(((0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF)); }
prefix_to_mask()     { int_to_ip "$(prefix_to_mask_int "$1")"; }

network_int()   { echo $(($(ip_to_int "$1") & $(prefix_to_mask_int "$2"))); }
broadcast_int() { echo $(($(network_int "$1" "$2") | (~$(prefix_to_mask_int "$2") & 0xFFFFFFFF))); }

# in_subnet IP NETZ-IP PREFIX
in_subnet() { (($(network_int "$1" "$3") == $(network_int "$2" "$3"))); }

hostname_valid() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; }

domain_valid() {
    local d=$1 label
    [[ ${#d} -le 253 && -n "$d" ]] || return 1
    local IFS=.
    for label in $d; do hostname_valid "$label" || return 1; done
    [[ "$d" != .* && "$d" != *. && "$d" != *..* ]]
}

# Liste aus "a b" oder "a,b" in Array zerlegen: split_list "STRING" ARRAYNAME
split_list() {
    local -n _out=$2
    local s=${1//,/ }
    # shellcheck disable=SC2206 # gewollte Worttrennung, Werte sind validierte IPs
    _out=($s)
}

# --------------------------------------------------------------------------
# Netzwerk-Konfiguration (/root/network.conf) laden + validieren
# Ergebnis: NET_MODE NET_IFACE NET_ADDRESS NET_PREFIX NET_GATEWAY
#           NET_DNS[] NET_DOMAIN NET_HOSTNAME
# --------------------------------------------------------------------------
NET_KEYS=(INTERFACE MODE ADDRESS PREFIX GATEWAY DNS DOMAIN HOSTNAME)

load_network_config() {
    local file=$1
    NET_MODE=""; NET_IFACE=""; NET_ADDRESS=""; NET_PREFIX=""; NET_GATEWAY=""
    NET_DNS=(); NET_DOMAIN=""; NET_HOSTNAME=""

    parse_config "$file" "${NET_KEYS[@]}" || return 1

    NET_IFACE=${CFG[INTERFACE]:-auto}
    if [[ "$NET_IFACE" != auto && ! "$NET_IFACE" =~ ^[A-Za-z0-9._-]{1,15}$ ]]; then
        cfg_err INTERFACE "'$NET_IFACE' ist kein gültiger Interface-Name (oder 'auto')."
    fi

    NET_MODE=${CFG[MODE]:-}
    case "$NET_MODE" in
        static|dhcp) ;;
        "") cfg_err MODE "fehlt. Erlaubt: MODE=static oder MODE=dhcp." ;;
        *)  cfg_err MODE "'$NET_MODE' ist ungültig. Erlaubt: static oder dhcp." ;;
    esac

    NET_DOMAIN=${CFG[DOMAIN]:-}
    if [[ -n "$NET_DOMAIN" ]] && ! domain_valid "$NET_DOMAIN"; then
        cfg_err DOMAIN "'$NET_DOMAIN' ist kein gültiger Domainname (z.B. lab.local)."
    fi
    NET_HOSTNAME=${CFG[HOSTNAME]:-}
    if [[ -n "$NET_HOSTNAME" ]] && ! hostname_valid "$NET_HOSTNAME"; then
        cfg_err HOSTNAME "'$NET_HOSTNAME' ist ungültig (nur a-z, 0-9, '-', max. 63 Zeichen, ohne Punkt)."
    fi

    local d
    if [[ -n "${CFG[DNS]:-}" ]]; then
        split_list "${CFG[DNS]}" NET_DNS
        for d in "${NET_DNS[@]}"; do
            ip_valid "$d" || cfg_err DNS "'$d' ist keine gültige IPv4-Adresse."
        done
        ((${#NET_DNS[@]} > 3)) && cfg_warn DNS "mehr als 3 DNS-Server - Linux nutzt nur die ersten 3."
    fi

    if [[ "$NET_MODE" == dhcp ]]; then
        local k
        for k in ADDRESS PREFIX GATEWAY DNS; do
            [[ -n "${CFG[$k]:-}" ]] && cfg_warn "$k" "wird bei MODE=dhcp ignoriert (kommt vom DHCP-Server)."
        done
        NET_DNS=()
        return 0
    fi
    [[ "$NET_MODE" == static ]] || return 0

    NET_ADDRESS=${CFG[ADDRESS]:-}
    NET_PREFIX=${CFG[PREFIX]:-}
    NET_GATEWAY=${CFG[GATEWAY]:-}
    NET_PREFIX=${NET_PREFIX#/}

    local addr_ok=0 prefix_ok=0
    if [[ -z "$NET_ADDRESS" ]]; then
        cfg_err ADDRESS "fehlt (bei MODE=static Pflicht), z.B. ADDRESS=192.168.10.5"
    elif [[ "$NET_ADDRESS" == */* ]]; then
        cfg_err ADDRESS "bitte ohne Prefix angeben - der Prefix gehört in PREFIX= (z.B. ADDRESS=${NET_ADDRESS%%/*} PREFIX=${NET_ADDRESS##*/})."
    elif ! ip_valid "$NET_ADDRESS"; then
        cfg_err ADDRESS "'$NET_ADDRESS' ist keine gültige IPv4-Adresse (4 Zahlen 0-255, keine führenden Nullen)."
    else
        addr_ok=1
    fi

    if [[ -z "$NET_PREFIX" ]]; then
        cfg_err PREFIX "fehlt (bei MODE=static Pflicht), z.B. PREFIX=24 für 255.255.255.0"
    elif [[ "$NET_PREFIX" == *.* ]]; then
        cfg_err PREFIX "bitte als Präfixlänge angeben, nicht als Netzmaske (255.255.255.0 = 24)."
    elif ! prefix_valid "$NET_PREFIX"; then
        cfg_err PREFIX "'$NET_PREFIX' ist ungültig - erlaubt ist 1 bis 30."
    elif ((NET_PREFIX > 30)); then
        cfg_err PREFIX "/$NET_PREFIX wird nicht unterstützt (kein Platz für Gateway und PXE-Clients) - maximal /30."
    else
        prefix_ok=1
    fi

    if ((addr_ok && prefix_ok)); then
        local a n b
        a=$(ip_to_int "$NET_ADDRESS"); n=$(network_int "$NET_ADDRESS" "$NET_PREFIX"); b=$(broadcast_int "$NET_ADDRESS" "$NET_PREFIX")
        ((a == n)) && cfg_err ADDRESS "$NET_ADDRESS ist die Netzadresse von $(int_to_ip "$n")/$NET_PREFIX - bitte eine Host-Adresse wählen."
        ((a == b)) && cfg_err ADDRESS "$NET_ADDRESS ist die Broadcast-Adresse von $(int_to_ip "$n")/$NET_PREFIX - bitte eine Host-Adresse wählen."
    fi

    if [[ -z "$NET_GATEWAY" ]]; then
        config_warning "$CFG_FILE: GATEWAY ist leer - es wird keine Default-Route gesetzt (nur lokales Subnetz erreichbar)."
    elif ! ip_valid "$NET_GATEWAY"; then
        cfg_err GATEWAY "'$NET_GATEWAY' ist keine gültige IPv4-Adresse."
    elif ((addr_ok && prefix_ok)); then
        if ! in_subnet "$NET_GATEWAY" "$NET_ADDRESS" "$NET_PREFIX"; then
            cfg_err GATEWAY "$NET_GATEWAY liegt nicht im Subnetz $(int_to_ip "$(network_int "$NET_ADDRESS" "$NET_PREFIX")")/$NET_PREFIX von ADDRESS=$NET_ADDRESS (Tippfehler oder falscher PREFIX?)."
        elif [[ "$NET_GATEWAY" == "$NET_ADDRESS" ]]; then
            cfg_err GATEWAY "darf nicht gleich ADDRESS sein."
        else
            local g
            g=$(ip_to_int "$NET_GATEWAY")
            ((g == $(network_int "$NET_ADDRESS" "$NET_PREFIX") || g == $(broadcast_int "$NET_ADDRESS" "$NET_PREFIX"))) &&
                cfg_err GATEWAY "$NET_GATEWAY ist Netz- oder Broadcast-Adresse."
        fi
    fi
    return 0
}

# --------------------------------------------------------------------------
# Interface auflösen ("auto" = erste physische NIC). Setzt RESOLVED_IFACE.
# --------------------------------------------------------------------------
list_physical_ifaces() {
    local d
    for d in "$VMT_SYSFS"/class/net/*; do
        [[ -e "$d/device" ]] || continue
        echo "${d##*/}"
    done | sort
}

resolve_interface() {
    local want=$1
    local -a phys=()
    mapfile -t phys < <(list_physical_ifaces)
    if [[ "$want" == auto ]]; then
        if ((${#phys[@]} == 0)); then
            fail "$EX_SYSTEM" "Keine Netzwerkkarte gefunden." \
                "Hat die VM in vCenter/Cloud Director eine verbundene vNIC?" \
                "Vorhandene Interfaces: $(cd "$VMT_SYSFS/class/net" 2>/dev/null && echo *)"
        fi
        if ((${#phys[@]} > 1)); then
            log_warn "Mehrere Netzwerkkarten gefunden (${phys[*]}) - INTERFACE=auto nimmt '${phys[0]}'."
            log_hint "Für eine andere Karte INTERFACE=<name> in der Konfig setzen."
        fi
        RESOLVED_IFACE=${phys[0]}
    else
        if [[ ! -e "$VMT_SYSFS/class/net/$want" ]]; then
            fail "$EX_CONFIG" "Interface '$want' (INTERFACE=) existiert nicht." \
                "Verfügbare Netzwerkkarten: ${phys[*]:-keine}" \
                "Oder INTERFACE=auto verwenden."
        fi
        RESOLVED_IFACE=$want
    fi
}

# Aktuelle IPv4-Adressen eines Interfaces (eine pro Zeile, mit /prefix)
iface_ipv4() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}'; }
