#!/bin/sh
# ==============================================================================
# RouteGuard (rgs) — OpenWrt Proxy <-> Zapret Guard & Diagnostics
# Version: 0.5.7
# Target: OpenWrt (BusyBox ash / POSIX sh), Podkop / NetShift + Zapret
# ==============================================================================

RGS_VERSION="0.5.7"
RGS_BIN="/usr/bin/rgs"
RGS_TMP="/tmp/rgs-audit"
RGS_BACKUP_DIR="/etc/rgs-backups"
RGS_BYPASS_STATE="/tmp/rgs-direct-bypass.state"

RGS_MARK_BEGIN="# >>> rgs-auto-begin (managed by RouteGuard, do not edit inside)"
RGS_MARK_END="# <<< rgs-auto-end"

SINGBOX_CFG="/etc/sing-box/config.json"
ZAPRET_CFG="/opt/zapret/config"
ZAPRET_IP_EXC="/opt/zapret/ipset/zapret-ip-exclude.txt"
ZAPRET_HOST_EXC="/opt/zapret/ipset/zapret-hosts-user-exclude.txt"
ZAPRET_HOST_USR="/opt/zapret/ipset/zapret-hosts-user.txt"
CLASH_API="http://127.0.0.1:9090"

# ANSI colors (disabled automatically when not a TTY)
if [ -t 1 ]; then
    C_RST='\033[0m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_RED='\033[31m'
    C_GRN='\033[32m'
    C_YLW='\033[33m'
    C_BLU='\033[34m'
    C_CYN='\033[36m'
else
    C_RST='' C_BOLD='' C_DIM='' C_RED='' C_GRN='' C_YLW='' C_BLU='' C_CYN=''
fi

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

ok()   { printf "${C_GRN}[OK]${C_RST}   %s\n" "$1"; }
warn() { printf "${C_YLW}[WARN]${C_RST} %s\n" "$1"; }
fail() { printf "${C_RED}[FAIL]${C_RST} %s\n" "$1"; }
info() { printf "${C_CYN}[INFO]${C_RST} %s\n" "$1"; }

hr() {
    printf "${C_DIM}------------------------------------------------------------${C_RST}\n"
}

pause() {
    if [ -t 0 ]; then
        printf "\n${C_DIM}Нажмите Enter для продолжения...${C_RST}"
        read -r _dummy
    fi
}

has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

is_running() {
    pidof "$1" >/dev/null 2>&1
}

is_ipv4() {
    echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$'
}

pkg_installed() {
    _pkg="$1"
    if has_cmd apk; then
        apk info -e "$_pkg" >/dev/null 2>&1 && return 0
    fi
    if has_cmd opkg; then
        opkg list-installed 2>/dev/null | grep -q "^${_pkg} " && return 0
    fi
    return 1
}

detect_proxy_pkg() {
    if [ -f /etc/config/netshift ] || pkg_installed netshift; then
        echo "netshift"
    elif [ -f /etc/config/podkop ] || pkg_installed podkop; then
        echo "podkop"
    else
        echo "none"
    fi
}

get_bootstrap_dns() {
    _pkg="$(detect_proxy_pkg)"
    _bdns=""
    if [ "$_pkg" != "none" ] && has_cmd uci; then
        _bdns="$(uci -q get "${_pkg}.settings.bootstrap_dns_server" 2>/dev/null)"
    fi
    if is_ipv4 "$_bdns"; then
        echo "$_bdns"
    else
        echo "1.1.1.1"
    fi
}

ensure_dirs() {
    mkdir -p "$RGS_TMP" "$RGS_BACKUP_DIR"
}

zapret_restart() {
    if [ -x /opt/zapret/ipset/create_ipset.sh ]; then
        info "Обновление ядерного nft-сета nozapret (create_ipset.sh)..."
        /opt/zapret/ipset/create_ipset.sh >/dev/null 2>&1
    fi
    if [ -x /etc/init.d/zapret ]; then
        info "Перезапуск Zapret..."
        /etc/init.d/zapret restart >/dev/null 2>&1
        sleep 1
        if is_running nfqws; then
            ok "Zapret перезапущен (nfqws активен)."
        else
            fail "Zapret не запустился после рестарта! Проверьте /opt/zapret/config."
        fi
    else
        warn "Служба /etc/init.d/zapret не найдена — перезапуск пропущен."
    fi
}

backup_zapret_lists() {
    ensure_dirs
    _ts="$(date +%Y%m%d_%H%M%S)"
    [ -f "$ZAPRET_IP_EXC" ] && cp "$ZAPRET_IP_EXC" "${RGS_BACKUP_DIR}/zapret-ip-exclude.${_ts}.bak"
    [ -f "$ZAPRET_HOST_EXC" ] && cp "$ZAPRET_HOST_EXC" "${RGS_BACKUP_DIR}/zapret-hosts-user-exclude.${_ts}.bak"
    [ -f "$ZAPRET_CFG" ] && cp "$ZAPRET_CFG" "${RGS_BACKUP_DIR}/zapret-config.${_ts}.bak"
    ok "Резервная копия сохранена в ${RGS_BACKUP_DIR} (метка ${_ts})."
}

# Convert nft set output (CIDRs, single IPs, and A.B.C.D-E.F.G.H intervals) into clean CIDRs
nft_elements_to_cidrs() {
    awk '
    function ip2int(ip,   a) {
        split(ip, a, ".")
        return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
    }
    function int2ip(n,   a, b, c, d) {
        d = n % 256; n = int(n / 256)
        c = n % 256; n = int(n / 256)
        b = n % 256; a = int(n / 256)
        return a "." b "." c "." d
    }
    function emit_range(s, e,   k, sz, nsz) {
        while (s <= e) {
            sz = 1; k = 0
            while (k < 32) {
                nsz = sz * 2
                if (s % nsz != 0 || s + nsz - 1 > e) break
                sz = nsz; k++
            }
            if (k == 0) print int2ip(s)
            else print int2ip(s) "/" (32 - k)
            s += sz
        }
    }
    {
        gsub(/[{},]/, " ")
        for (i = 1; i <= NF; i++) {
            tok = $i
            if (tok ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
                split(tok, r, "-")
                emit_range(ip2int(r[1]), ip2int(r[2]))
            } else if (tok ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) {
                print tok
            }
        }
    }'
}

get_local_ipv4() {
    nslookup "$1" 127.0.0.1 2>/dev/null \
        | awk '/^Name:/{found=1; next} found && /^Address/{print $NF}' \
        | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | grep -v '^127\.' | head -n1
}

# Strip managed rgs-auto block from a file -> stdout
strip_managed_block() {
    _file="$1"
    [ -f "$_file" ] || return 0
    awk '
        /^# >>> rgs-auto-begin/ { skip=1; next }
        /^# <<< rgs-auto-end/   { skip=0; next }
        !skip { print }
    ' "$_file"
}

# Extract only entries currently inside managed rgs-auto block -> stdout
extract_managed_block() {
    _file="$1"
    [ -f "$_file" ] || return 0
    awk '
        /^# >>> rgs-auto-begin/ { inside=1; next }
        /^# <<< rgs-auto-end/   { inside=0; next }
        inside && $0 !~ /^[[:space:]]*(#|$)/ { print }
    ' "$_file" | sort -u
}

# ------------------------------------------------------------------------------
# Status Header (one service per line)
# ------------------------------------------------------------------------------

render_header() {
    [ -t 1 ] && clear
    printf "${C_BOLD}${C_CYN}┌──────────────────────────────────────────────────────────┐${C_RST}\n"
    printf "${C_BOLD}${C_CYN}│  RouteGuard v%-6s |  OpenWrt Proxy <-> Zapret Guard    │${C_RST}\n" "$RGS_VERSION"
    printf "${C_BOLD}${C_CYN}└──────────────────────────────────────────────────────────┘${C_RST}\n"

    if [ -f "$RGS_BYPASS_STATE" ]; then
        printf "  ${C_RED}${C_BOLD}!!! РЕЖИМ DIRECT BYPASS АКТИВЕН (обходы остановлены) !!!${C_RST}\n"
    fi

    # Proxy UI (Podkop / NetShift)
    if [ -f /etc/config/podkop ] || pkg_installed podkop; then
        printf "  Podkop    : ${C_GRN}установлен${C_RST}\n"
    fi
    if [ -f /etc/config/netshift ] || pkg_installed netshift; then
        printf "  NetShift  : ${C_GRN}установлен${C_RST}\n"
    fi
    if [ "$(detect_proxy_pkg)" = "none" ]; then
        printf "  Proxy UI  : ${C_DIM}не найден (режим Zapret-only)${C_RST}\n"
    fi

    # sing-box
    if has_cmd sing-box; then
        if is_running sing-box; then
            printf "  sing-box  : ${C_GRN}работает${C_RST} (PID %s)\n" "$(pidof sing-box)"
        else
            printf "  sing-box  : ${C_YLW}установлен, но остановлен${C_RST}\n"
        fi
    else
        printf "  sing-box  : ${C_DIM}не установлен${C_RST}\n"
    fi

    # Zapret / nfqws
    if [ -f "$ZAPRET_CFG" ] || [ -x /etc/init.d/zapret ]; then
        if is_running nfqws; then
            _pn="$(grep -E '^POSTNAT=' "$ZAPRET_CFG" 2>/dev/null | head -n1 | cut -d= -f2)"
            _fo="$(grep -E '^FLOWOFFLOAD=' "$ZAPRET_CFG" 2>/dev/null | head -n1 | cut -d= -f2)"
            if has_cmd nft && nft list set inet zapret nozapret >/dev/null 2>&1; then
                _noz_cnt="$(nft list set inet zapret nozapret 2>/dev/null | nft_elements_to_cidrs | wc -l | tr -d ' ')"
                _noz_info=" | nozapret: ${_noz_cnt}"
            else
                _noz_info=""
            fi
            printf "  Zapret    : ${C_GRN}работает${C_RST} (nfqws | POSTNAT=%s | FLOWOFFLOAD=%s%s)\n" \
                "${_pn:-?}" "${_fo:-?}" "$_noz_info"
        else
            printf "  Zapret    : ${C_RED}установлен, но nfqws остановлен${C_RST}\n"
        fi
    else
        printf "  Zapret    : ${C_DIM}не установлен${C_RST}\n"
    fi

    # dnsmasq + selective QUIC block status
    if [ "$(uci -q get firewall.rgs_quic_rule.target)" = "REJECT" ]; then
        _qcnt=0
        if has_cmd nft && nft list set inet fw4 rgs_quic_block >/dev/null 2>&1; then
            _qcnt="$(nft list set inet fw4 rgs_quic_block 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | wc -l | tr -d ' ')"
        fi
        _quic_st=" | QUIC-sel: ${C_GRN}ON${C_RST} (${_qcnt} IP)"
    else
        _quic_st=""
    fi
    if is_running dnsmasq; then
        printf "  dnsmasq   : ${C_GRN}работает${C_RST}%b\n" "$_quic_st"
    else
        printf "  dnsmasq   : ${C_RED}остановлен${C_RST}%b\n" "$_quic_st"
    fi

    # Cron sync
    if crontab -l 2>/dev/null | grep -q 'rgs sync'; then
        _cmin="$(crontab -l 2>/dev/null | grep 'rgs sync' | head -n1 | awk '{print $1}')"
        printf "  Cron sync : ${C_GRN}активен${C_RST} (каждый час в :%s)\n" "$_cmin"
    else
        printf "  Cron sync : ${C_DIM}не настроен${C_RST}\n"
    fi
    hr
}

# ------------------------------------------------------------------------------
# Config Extraction (Source of Truth: Podkop / NetShift UCI + sing-box + nft)
# ------------------------------------------------------------------------------

resolve_to_ipv4() {
    _host="$1"
    if is_ipv4 "$_host"; then
        echo "$_host"
        return
    fi
    _ext_dns="$(get_bootstrap_dns)"
    nslookup "$_host" "$_ext_dns" 2>/dev/null \
        | awk '/^Name:/{found=1; next} found && /^Address/{print $NF}' \
        | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
        | grep -Ev '^(127\.|10\.|192\.168\.|198\.1[89]\.|0\.0\.0\.0)' \
        | sort -u
}

extract_host_from_uri() {
    echo "$1" | sed 's|^[a-zA-Z0-9+.-]*://||; s|/.*||; s|:.*||'
}

extract_config_targets() {
    ensure_dirs
    : > "${RGS_TMP}/want_ips.raw"
    : > "${RGS_TMP}/want_hosts.raw"
    : > "${RGS_TMP}/nft_subnets.raw"

    # Always shield FakeIP pool from Zapret
    echo "198.18.0.0/15" >> "${RGS_TMP}/want_ips.raw"

    # 1. Extract from /etc/sing-box/config.json (outbounds, DNS servers, route rules)
    if [ -f "$SINGBOX_CFG" ]; then
        if has_cmd jsonfilter; then
            jsonfilter -i "$SINGBOX_CFG" -e '@.outbounds[*].server' 2>/dev/null | while read -r _srv; do
                [ -z "$_srv" ] && continue
                case "$_srv" in
                    127.*|localhost|::1) continue ;;
                esac
                resolve_to_ipv4 "$_srv" >> "${RGS_TMP}/want_ips.raw"
            done
            {
                jsonfilter -i "$SINGBOX_CFG" -e '@.dns.servers[*].address' 2>/dev/null
                jsonfilter -i "$SINGBOX_CFG" -e '@.dns.servers[*].server' 2>/dev/null
            } | while read -r _dns; do
                [ -z "$_dns" ] && continue
                case "$_dns" in
                    local|rcode*|fakeip|127.*|localhost|::1) continue ;;
                esac
                _dh="$(extract_host_from_uri "$_dns")"
                [ -z "$_dh" ] && continue
                if is_ipv4 "$_dh"; then
                    echo "$_dh" >> "${RGS_TMP}/want_ips.raw"
                else
                    echo "$_dh" >> "${RGS_TMP}/want_hosts.raw"
                    resolve_to_ipv4 "$_dh" >> "${RGS_TMP}/want_ips.raw"
                fi
            done
            jsonfilter -i "$SINGBOX_CFG" -e '@.route.rules[*].ip_cidr[*]' 2>/dev/null >> "${RGS_TMP}/want_ips.raw"
            jsonfilter -i "$SINGBOX_CFG" -e '@.route.rules[*].domain[*]' 2>/dev/null >> "${RGS_TMP}/want_hosts.raw"
            jsonfilter -i "$SINGBOX_CFG" -e '@.route.rules[*].domain_suffix[*]' 2>/dev/null >> "${RGS_TMP}/want_hosts.raw"
        elif has_cmd jq; then
            jq -r '.outbounds[]?.server // empty' "$SINGBOX_CFG" 2>/dev/null | while read -r _srv; do
                [ -z "$_srv" ] && continue
                case "$_srv" in
                    127.*|localhost|::1) continue ;;
                esac
                resolve_to_ipv4 "$_srv" >> "${RGS_TMP}/want_ips.raw"
            done
            jq -r '.dns.servers[]? | (.address // .server // empty)' "$SINGBOX_CFG" 2>/dev/null | while read -r _dns; do
                [ -z "$_dns" ] && continue
                case "$_dns" in
                    local|rcode*|fakeip|127.*|localhost|::1) continue ;;
                esac
                _dh="$(extract_host_from_uri "$_dns")"
                [ -z "$_dh" ] && continue
                if is_ipv4 "$_dh"; then
                    echo "$_dh" >> "${RGS_TMP}/want_ips.raw"
                else
                    echo "$_dh" >> "${RGS_TMP}/want_hosts.raw"
                    resolve_to_ipv4 "$_dh" >> "${RGS_TMP}/want_ips.raw"
                fi
            done
            jq -r '.route.rules[]?.ip_cidr[]? // empty' "$SINGBOX_CFG" 2>/dev/null >> "${RGS_TMP}/want_ips.raw"
            jq -r '.route.rules[]? | (.domain[]?, .domain_suffix[]?) // empty' "$SINGBOX_CFG" 2>/dev/null >> "${RGS_TMP}/want_hosts.raw"
        else
            warn "Не найден ни jsonfilter, ни jq — парсинг sing-box пропущен."
        fi
    fi

    # 2. Extract DNS/bootstrap servers & multi-line user lists from UCI (Podkop / NetShift)
    _pkg="$(detect_proxy_pkg)"
    if [ "$_pkg" != "none" ] && has_cmd uci; then
        for _dopt in dns_server bootstrap_dns_server; do
            _dval="$(uci -q get "${_pkg}.settings.${_dopt}" 2>/dev/null)"
            [ -z "$_dval" ] && continue
            _dh="$(extract_host_from_uri "$_dval")"
            [ -z "$_dh" ] && continue
            if is_ipv4 "$_dh"; then
                echo "$_dh" >> "${RGS_TMP}/want_ips.raw"
            else
                echo "$_dh" >> "${RGS_TMP}/want_hosts.raw"
                resolve_to_ipv4 "$_dh" >> "${RGS_TMP}/want_ips.raw"
            fi
        done

        _sections="$(uci -q show "$_pkg" | awk -F'[.=]' '$3 == "section" {print $2}' | sort -u)"
        [ -z "$_sections" ] && _sections="main"
        for _sec in $_sections; do
            for _opt in user_subnets_text custom_subnets subnets_list user_subnets; do
                uci -q get "${_pkg}.${_sec}.${_opt}" 2>/dev/null \
                    | sed 's|//.*||; s|#.*||' \
                    | tr ' ,' '\n' >> "${RGS_TMP}/want_ips.raw"
            done
            for _opt in user_domains_text custom_domains domains_list user_domains; do
                uci -q get "${_pkg}.${_sec}.${_opt}" 2>/dev/null \
                    | sed 's|//.*||; s|#.*||' \
                    | tr ' ,' '\n' >> "${RGS_TMP}/want_hosts.raw"
            done
        done
    fi

    # 3. Dynamically discover live compiled *subnets* sets in PodkopTable / NetShift
    if has_cmd nft; then
        nft list sets 2>/dev/null | awk '
            /^table / { fam=$2; tbl=$3 }
            /^[[:space:]]*set / && (tbl == "PodkopTable" || tbl == "NetShift" || tbl == "NetShiftTable") {
                sname=$2
                if (sname ~ /subnet/) print fam " " tbl " " sname
            }
        ' | while read -r _fam _tbl _set; do
            [ -z "$_set" ] && continue
            nft list set "$_fam" "$_tbl" "$_set" 2>/dev/null \
                | nft_elements_to_cidrs \
                >> "${RGS_TMP}/nft_subnets.raw"
        done
        cat "${RGS_TMP}/nft_subnets.raw" >> "${RGS_TMP}/want_ips.raw"
    fi

    # 4. Normalize & deduplicate (BusyBox-safe tr A-Z a-z; exclude RFC1918/loopback)
    grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?' "${RGS_TMP}/want_ips.raw" \
        | grep -Ev '^(127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|0\.0\.0\.0)' \
        | sort -u > "${RGS_TMP}/want_ips.lst"

    sed 's/^\.//; s/^[[:space:]]*//; s/[[:space:]]*$//' "${RGS_TMP}/want_hosts.raw" \
        | grep -E '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$' \
        | tr 'A-Z' 'a-z' \
        | sort -u > "${RGS_TMP}/want_hosts.lst"
}

# Build target managed block (excluding lines already present in manual portion)
# and compute missing (to add) + stale (to remove from managed block)
compute_zapret_diff() {
    : > "${RGS_TMP}/missing_ips.lst"
    : > "${RGS_TMP}/stale_ips.lst"
    : > "${RGS_TMP}/desired_auto_ips.lst"

    : > "${RGS_TMP}/missing_hosts.lst"
    : > "${RGS_TMP}/stale_hosts.lst"
    : > "${RGS_TMP}/desired_auto_hosts.lst"

    # --- IP/CIDR ---
    strip_managed_block "$ZAPRET_IP_EXC" > "${RGS_TMP}/manual_ips.txt"
    extract_managed_block "$ZAPRET_IP_EXC" > "${RGS_TMP}/cur_auto_ips.lst"

    while read -r _ip; do
        [ -z "$_ip" ] && continue
        if ! grep -Fqx "$_ip" "${RGS_TMP}/manual_ips.txt" 2>/dev/null; then
            echo "$_ip" >> "${RGS_TMP}/desired_auto_ips.lst"
            grep -Fqx "$_ip" "${RGS_TMP}/cur_auto_ips.lst" 2>/dev/null || echo "$_ip" >> "${RGS_TMP}/missing_ips.lst"
        fi
    done < "${RGS_TMP}/want_ips.lst"

    while read -r _old; do
        [ -z "$_old" ] && continue
        grep -Fqx "$_old" "${RGS_TMP}/desired_auto_ips.lst" 2>/dev/null || echo "$_old" >> "${RGS_TMP}/stale_ips.lst"
    done < "${RGS_TMP}/cur_auto_ips.lst"

    # --- Hosts ---
    strip_managed_block "$ZAPRET_HOST_EXC" > "${RGS_TMP}/manual_hosts.txt"
    extract_managed_block "$ZAPRET_HOST_EXC" > "${RGS_TMP}/cur_auto_hosts.lst"

    while read -r _dom; do
        [ -z "$_dom" ] && continue
        if ! grep -Fqx "$_dom" "${RGS_TMP}/manual_hosts.txt" 2>/dev/null; then
            echo "$_dom" >> "${RGS_TMP}/desired_auto_hosts.lst"
            grep -Fqx "$_dom" "${RGS_TMP}/cur_auto_hosts.lst" 2>/dev/null || echo "$_dom" >> "${RGS_TMP}/missing_hosts.lst"
        fi
    done < "${RGS_TMP}/want_hosts.lst"

    while read -r _old; do
        [ -z "$_old" ] && continue
        grep -Fqx "$_old" "${RGS_TMP}/desired_auto_hosts.lst" 2>/dev/null || echo "$_old" >> "${RGS_TMP}/stale_hosts.lst"
    done < "${RGS_TMP}/cur_auto_hosts.lst"
}

write_managed_file() {
    _target="$1"
    _manual="$2"
    _desired="$3"
    _candidate="${RGS_TMP}/candidate.$(basename "$_target")"

    mkdir -p "$(dirname "$_target")"
    touch "$_target"

    # Keep manual lines (trimming trailing blank lines) + fresh managed block
    awk '{lines[NR]=$0} END {
        last=NR
        while (last > 0 && lines[last] ~ /^[[:space:]]*$/) last--
        for (i=1; i<=last; i++) print lines[i]
    }' "$_manual" > "$_candidate"

    if [ -s "$_desired" ]; then
        {
            [ -s "$_candidate" ] && printf "\n"
            printf "%s\n" "$RGS_MARK_BEGIN"
            cat "$_desired"
            printf "%s\n" "$RGS_MARK_END"
        } >> "$_candidate"
    fi

    if cmp -s "$_target" "$_candidate" 2>/dev/null; then
        rm -f "$_candidate"
        return 1
    fi
    mv "$_candidate" "$_target"
    return 0
}

# ------------------------------------------------------------------------------
# 1. Audit & Managed Shielding
# ------------------------------------------------------------------------------

apply_shielding() {
    _silent="${1:-0}"
    _changed=0

    _miss_ip_cnt="$(wc -l < "${RGS_TMP}/missing_ips.lst" | tr -d ' ')"
    _stale_ip_cnt="$(wc -l < "${RGS_TMP}/stale_ips.lst" | tr -d ' ')"
    _miss_host_cnt="$(wc -l < "${RGS_TMP}/missing_hosts.lst" | tr -d ' ')"
    _stale_host_cnt="$(wc -l < "${RGS_TMP}/stale_hosts.lst" | tr -d ' ')"

    if [ "$_miss_ip_cnt" -eq 0 ] && [ "$_stale_ip_cnt" -eq 0 ] && [ "$_miss_host_cnt" -eq 0 ] && [ "$_stale_host_cnt" -eq 0 ]; then
        [ "$_silent" -eq 0 ] && ok "Синхронизация не требуется — управляемый блок rgs-auto актуален."
        return 0
    fi

    [ "$_silent" -eq 0 ] && backup_zapret_lists

    if write_managed_file "$ZAPRET_IP_EXC" "${RGS_TMP}/manual_ips.txt" "${RGS_TMP}/desired_auto_ips.lst"; then
        _changed=1
        [ "$_silent" -eq 0 ] && ok "zapret-ip-exclude.txt обновлён (+${_miss_ip_cnt} / -${_stale_ip_cnt})."
    fi

    if write_managed_file "$ZAPRET_HOST_EXC" "${RGS_TMP}/manual_hosts.txt" "${RGS_TMP}/desired_auto_hosts.lst"; then
        _changed=1
        [ "$_silent" -eq 0 ] && ok "zapret-hosts-user-exclude.txt обновлён (+${_miss_host_cnt} / -${_stale_host_cnt})."
    fi

    if [ "$_changed" -eq 1 ]; then
        zapret_restart
    fi
}

run_audit() {
    _mode="${1:-interactive}" # interactive | readonly | auto-shield
    printf "\n${C_BOLD}=== Аудит конфигов и экранирования Zapret ===${C_RST}\n"

    if [ ! -f "$SINGBOX_CFG" ] && [ "$(detect_proxy_pkg)" = "none" ]; then
        warn "Ни Podkop, ни NetShift, ни /etc/sing-box/config.json не найдены."
        return 1
    fi

    info "Чтение правил из sing-box, UCI (DNS/bootstrap: $(get_bootstrap_dns)) и nftables..."
    extract_config_targets
    compute_zapret_diff

    _want_ip_cnt="$(wc -l < "${RGS_TMP}/want_ips.lst" | tr -d ' ')"
    _nft_sub_cnt="$(sort -u "${RGS_TMP}/nft_subnets.raw" 2>/dev/null | wc -l | tr -d ' ')"
    _want_host_cnt="$(wc -l < "${RGS_TMP}/want_hosts.lst" | tr -d ' ')"
    _miss_ip_cnt="$(wc -l < "${RGS_TMP}/missing_ips.lst" | tr -d ' ')"
    _stale_ip_cnt="$(wc -l < "${RGS_TMP}/stale_ips.lst" | tr -d ' ')"
    _miss_host_cnt="$(wc -l < "${RGS_TMP}/missing_hosts.lst" | tr -d ' ')"
    _stale_host_cnt="$(wc -l < "${RGS_TMP}/stale_hosts.lst" | tr -d ' ')"

    printf "  Найдено IP / подсетей (всего / из nft subnets) : %s (%s из nft)\n" "$_want_ip_cnt" "$_nft_sub_cnt"
    printf "  Найдено туннельных и DNS-доменов в конфиге     : %s\n" "$_want_host_cnt"
    hr

    if [ "$_miss_ip_cnt" -eq 0 ] && [ "$_stale_ip_cnt" -eq 0 ]; then
        ok "zapret-ip-exclude.txt: все IP/подсети актуальны."
    else
        [ "$_miss_ip_cnt" -gt 0 ] && {
            warn "Не экранировано IP/подсетей: ${_miss_ip_cnt}"
            head -n 15 "${RGS_TMP}/missing_ips.lst" | sed 's/^/    + /'
            [ "$_miss_ip_cnt" -gt 15 ] && printf "    ... и ещё %s\n" "$((_miss_ip_cnt - 15))"
        }
        [ "$_stale_ip_cnt" -gt 0 ] && {
            info "Устарело в блоке rgs-auto (будет удалено): ${_stale_ip_cnt}"
            head -n 10 "${RGS_TMP}/stale_ips.lst" | sed 's/^/    - /'
        }
    fi

    if [ "$_miss_host_cnt" -eq 0 ] && [ "$_stale_host_cnt" -eq 0 ]; then
        ok "zapret-hosts-user-exclude.txt: все туннельные и DNS-домены актуальны."
    else
        [ "$_miss_host_cnt" -gt 0 ] && {
            warn "Не экранировано доменов: ${_miss_host_cnt}"
            head -n 15 "${RGS_TMP}/missing_hosts.lst" | sed 's/^/    + /'
            [ "$_miss_host_cnt" -gt 15 ] && printf "    ... и ещё %s\n" "$((_miss_host_cnt - 15))"
        }
        [ "$_stale_host_cnt" -gt 0 ] && {
            info "Устарело доменов в блоке rgs-auto (будет удалено): ${_stale_host_cnt}"
            head -n 10 "${RGS_TMP}/stale_hosts.lst" | sed 's/^/    - /'
        }
    fi

    if has_cmd nft && nft list set inet zapret nozapret >/dev/null 2>&1; then
        _noz_cnt="$(nft list set inet zapret nozapret 2>/dev/null | nft_elements_to_cidrs | wc -l | tr -d ' ')"
        ok "В ядре активен nft-сет inet zapret nozapret (${_noz_cnt} IP/подсетей)."
    elif is_running nfqws; then
        warn "nft-сет inet zapret nozapret не найден — проверьте, подключён ли ip-exclude в Zapret."
    fi

    if [ "$_miss_ip_cnt" -gt 0 ] || [ "$_stale_ip_cnt" -gt 0 ] || [ "$_miss_host_cnt" -gt 0 ] || [ "$_stale_host_cnt" -gt 0 ]; then
        if [ "$_mode" = "auto-shield" ]; then
            apply_shielding 0
        elif [ "$_mode" = "interactive" ] && [ -t 0 ]; then
            printf "\nСинхронизировать управляемый блок rgs-auto в Zapret сейчас? [y/N]: "
            read -r _ans
            case "$_ans" in
                y|Y|д|Д) apply_shielding 0 ;;
                *) info "Изменения не внесены." ;;
            esac
        fi
    fi
}

# ------------------------------------------------------------------------------
# 2. Diagnostics Submenu & Scanners
# ------------------------------------------------------------------------------

diag_dns() {
    printf "\n${C_BOLD}[DNS] Разделение FakeIP (198.18-19) vs Direct/Zapret + AAAA${C_RST}\n"
    extract_config_targets

    _tun_sample="$(head -n 1 "${RGS_TMP}/want_hosts.lst")"
    [ -z "$_tun_sample" ] && _tun_sample="claude.ai"
    _tun_res="$(get_local_ipv4 "$_tun_sample")"
    if echo "$_tun_res" | grep -Eq '^198\.1[89]\.'; then
        ok "Туннель  (${_tun_sample}) -> ${_tun_res} (FakeIP)"
    else
        warn "Туннель  (${_tun_sample}) -> ${_tun_res:-NONE} (ожидался FakeIP 198.18.x.x)"
    fi

    for _d in youtube.com discord.com ya.ru; do
        _res="$(get_local_ipv4 "$_d")"
        if echo "$_res" | grep -Eq '^198\.1[89]\.'; then
            fail "Утечка!  (${_d}) -> ${_res} (ушёл в FakeIP вместо Direct/Zapret!)"
        elif [ -n "$_res" ]; then
            ok "Direct/Z (${_d}) -> ${_res}"
        else
            fail "Direct/Z (${_d}) -> NONE"
        fi
    done

    _aaaa_res="$(nslookup -type=AAAA ya.ru 127.0.0.1 2>/dev/null \
        | awk '/^Name:/{found=1; next} found && /^Address/{print $NF}' \
        | grep ':' | grep -Ev '^(::1|127\.)' | head -n1)"
    _fa="$(uci -q get dhcp.@dnsmasq[0].filter_aaaa)"
    if [ "$_fa" = "1" ]; then
        if [ -z "$_aaaa_res" ]; then
            ok "Фильтрация AAAA (filter_aaaa=1): IPv6-ответы не просачиваются."
        else
            warn "filter_aaaa=1, но AAAA вернул ${_aaaa_res}!"
        fi
    else
        info "filter_aaaa не включён (значение: ${_fa:-0}; AAAA для ya.ru: ${_aaaa_res:-пусто})."
    fi
}

diag_https() {
    printf "\n${C_BOLD}[HTTPS] Живые пробы по контурам (таймаут 5с)${C_RST}\n"
    if ! has_cmd curl; then
        warn "Утилита curl не установлена."
        return
    fi

    for _pair in \
        "Direct|https://ya.ru" \
        "Direct|https://yastatic.net" \
        "Zapret|https://www.youtube.com" \
        "Zapret|https://discord.com" \
        "Tunnel|https://api.telegram.org" \
        "Tunnel|https://claude.ai"
    do
        _label="$(echo "$_pair" | cut -d'|' -f1)"
        _url="$(echo "$_pair" | cut -d'|' -f2)"
        _out="$(curl -4 -sS -o /dev/null -m 5 -w '%{http_code}|%{time_total}' "$_url" 2>/dev/null)"
        _code="$(echo "$_out" | cut -d'|' -f1)"
        _time="$(echo "$_out" | cut -d'|' -f2)"
        if [ -n "$_code" ] && [ "$_code" != "000" ]; then
            ok "$(printf '%-6s %-26s -> HTTP %s (%ss)' "$_label" "$_url" "$_code" "$_time")"
        else
            fail "$(printf '%-6s %-26s -> таймаут / reset' "$_label" "$_url")"
        fi
    done
}

diag_latency() {
    printf "\n${C_BOLD}[PING & WAN IP] Прямой IP и задержки до VPN-аутбаундов${C_RST}\n"
    if has_cmd curl; then
        _wan_ip="$(curl -4 -sS -m 4 https://api.ipify.org 2>/dev/null)"
        info "Прямой внешний IP (WAN): ${_wan_ip:-не удалось получить}"
    fi

    if [ ! -f "$SINGBOX_CFG" ]; then
        warn "Файл ${SINGBOX_CFG} не найден."
        return
    fi

    _srvs=""
    if has_cmd jsonfilter; then
        _srvs="$(jsonfilter -i "$SINGBOX_CFG" -e '@.outbounds[*].server' 2>/dev/null | sort -u)"
    elif has_cmd jq; then
        _srvs="$(jq -r '.outbounds[]?.server // empty' "$SINGBOX_CFG" 2>/dev/null | sort -u)"
    fi

    if [ -z "$_srvs" ]; then
        warn "Внешние серверы outbounds в ${SINGBOX_CFG} не найдены."
        return
    fi

    for _s in $_srvs; do
        case "$_s" in
            127.*|localhost|::1|"") continue ;;
        esac
        _pout="$(ping -c 3 -W 2 "$_s" 2>/dev/null)"
        _loss="$(echo "$_pout" | grep -Eo '[0-9]+% packet loss' | head -n1)"
        _avg="$(echo "$_pout" | awk -F'/' '/round-trip|rtt/ {print $5 " ms"}' | head -n1)"
        if [ "$_loss" = "0% packet loss" ]; then
            ok "$(printf '%-28s -> avg %-10s (%s)' "$_s" "${_avg:-?}" "$_loss")"
        elif [ -n "$_avg" ]; then
            warn "$(printf '%-28s -> avg %-10s (%s)' "$_s" "$_avg" "${_loss:-потери}")"
        else
            fail "$(printf '%-28s -> недоступен / 100%% loss' "$_s")"
        fi
    done
}

diag_check_domain() {
    _dom="$1"
    if [ -z "$_dom" ] && [ -t 0 ]; then
        printf "Введите домен для проверки (например, claude.ai): "
        read -r _dom
    fi
    [ -z "$_dom" ] && return
    _dom="$(echo "$_dom" | tr 'A-Z' 'a-z' | sed 's|^https\?://||; s|/.*||')"

    ensure_dirs
    printf "\n${C_BOLD}[CHECK] Диагностика домена: %s${C_RST}\n" "$_dom"

    _ip="$(get_local_ipv4 "$_dom")"
    if echo "$_ip" | grep -Eq '^198\.1[89]\.'; then
        ok "DNS (127.0.0.1) : ${_ip} (FakeIP / Туннель)"
    elif [ -n "$_ip" ]; then
        ok "DNS (127.0.0.1) : ${_ip} (Direct / Zapret)"
    else
        fail "DNS (127.0.0.1) : нет ответа"
    fi

    _in_exc="НЕТ"; _in_usr="НЕТ"
    [ -f "$ZAPRET_HOST_EXC" ] && grep -Fqx "$_dom" "$ZAPRET_HOST_EXC" 2>/dev/null && _in_exc="ДА"
    [ -f "$ZAPRET_HOST_USR" ] && grep -Fqx "$_dom" "$ZAPRET_HOST_USR" 2>/dev/null && _in_usr="ДА"
    info "Zapret списки   : exclude [${_in_exc}] | hostlist [${_in_usr}]"

    if [ -x /usr/bin/netshift ]; then
        info "Маршрут NetShift:"
        /usr/bin/netshift check_route "$_dom" 2>/dev/null | sed 's/^/  /'
    fi

    if has_cmd curl; then
        _hdr="${RGS_TMP}/check.hdr"
        _err="${RGS_TMP}/check.err"
        _meta="$(curl -4 -sS -o /dev/null -D "$_hdr" -m 6             -w '%{http_code}|%{time_appconnect}|%{time_total}'             "https://${_dom}" 2>"$_err")"
        _code="$(echo "$_meta" | cut -d'|' -f1)"
        _tls="$(echo "$_meta" | cut -d'|' -f2)"
        _tot="$(echo "$_meta" | cut -d'|' -f3)"

        if [ -n "$_code" ] && [ "$_code" != "000" ]; then
            _proto="$(grep -iE '^HTTP/' "$_hdr" 2>/dev/null | tail -n1 | awk '{print $1}')"
            _srv="$(grep -iE '^server:' "$_hdr" 2>/dev/null | tail -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
            _loc="$(grep -iE '^location:' "$_hdr" 2>/dev/null | tail -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
            _cf="$(grep -iE '^cf-mitigated:' "$_hdr" 2>/dev/null | tail -n1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"

            _extra=""
            [ -n "$_srv" ] && _extra="${_extra} | сервер: ${_srv}"
            [ -n "$_cf" ] && _extra="${_extra} | антибот: ${_cf}"
            ok "HTTPS (${_proto:-HTTP}) : код ${_code} | TLS ${_tls}s | всего ${_tot}s${_extra}"
            [ -n "$_loc" ] && info "Редирект        : ${_loc}"
        else
            _emsg="$(head -n1 "$_err" 2>/dev/null | sed 's/^curl: ([0-9]*) //')"
            fail "HTTPS           : нет ответа (${_emsg:-таймаут / reset})"
        fi
        rm -f "$_hdr" "$_err"
    fi
}

diag_dns_capture() {
    printf "\n${C_BOLD}[DNS-CAPTURE] 15-секундный захват DNS-запросов устройства${C_RST}\n"
    if [ -r /tmp/dhcp.leases ]; then
        info "Активные устройства в LAN (/tmp/dhcp.leases):"
        awk '{printf "  %-16s %-18s %s\n", $3, $2, $4}' /tmp/dhcp.leases
    fi
    printf "\nВведите IP устройства (или Enter для отмены): "
    read -r _dev_ip
    [ -z "$_dev_ip" ] && return

    trap 'uci set dhcp.@dnsmasq[0].logqueries=0; uci commit dhcp >/dev/null 2>&1; /etc/init.d/dnsmasq reload >/dev/null 2>&1; trap - INT TERM' INT TERM
    uci set dhcp.@dnsmasq[0].logqueries='1'
    /etc/init.d/dnsmasq reload >/dev/null 2>&1
    info "Запись 15 секунд... Откройте приложение или обновите страницу на ${_dev_ip}."
    sleep 15
    uci set dhcp.@dnsmasq[0].logqueries='0'
    /etc/init.d/dnsmasq reload >/dev/null 2>&1
    trap - INT TERM

    printf "\n${C_BOLD}Последние DNS-запросы от %s:${C_RST}\n" "$_dev_ip"
    logread | grep "$_dev_ip" | grep -iE 'query\[A|reply' | tail -n 40
}

diag_conntrack() {
    printf "\n${C_BOLD}[CONNTRACK] Срез зависших соединений (SYN_SENT на 80/443)${C_RST}\n"
    if [ ! -r /proc/net/nf_conntrack ]; then
        warn "Файл /proc/net/nf_conntrack недоступен."
        return
    fi

    _stuck="$(grep 'SYN_SENT' /proc/net/nf_conntrack 2>/dev/null | grep -E 'dport=(80|443) ')"
    if [ -z "$_stuck" ]; then
        ok "Зависших SYN_SENT соединений на портах 80/443 не обнаружено."
    else
        _cnt="$(echo "$_stuck" | wc -l | tr -d ' ')"
        warn "Найдено зависших SYN_SENT: ${_cnt} (топ-5 целевых IP):"
        echo "$_stuck" | awk '{
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^dst=/) { sub(/^dst=/, "", $i); print $i; break }
            }
        }' | sort | uniq -c | sort -rn | head -n 5 | sed 's/^/    /'
    fi
}

diag_nfqws() {
    printf "\n${C_BOLD}[NFQWS] Инспекция параметров Zapret${C_RST}\n"
    if ! is_running nfqws; then
        fail "Процесс nfqws не запущен."
        return
    fi
    for _pid in $(pidof nfqws); do
        _cmd="$(tr '\0' ' ' < "/proc/${_pid}/cmdline" 2>/dev/null)"
        _qnum="$(echo "$_cmd" | grep -Eo -- '--qnum=[0-9]+' | head -n1 | cut -d= -f2)"
        printf "  ${C_BOLD}PID %s${C_RST} (qnum=%s):\n" "$_pid" "${_qnum:-?}"

        echo "$_cmd" | sed 's/ --new /\n/g' | awk '
        {
            flt=""; lst=""; l7=""; des=""; fl=""; rep=""; cut=""
            n = split($0, a, " ")
            for (i = 1; i <= n; i++) {
                t = a[i]
                if (t ~ /^--filter-(tcp|udp)=/) {
                    sub(/^--filter-/, "", t); flt = (flt ? flt "," t : t)
                } else if (t ~ /^--filter-l7=/) {
                    sub(/^--filter-l7=/, "", t); l7 = t
                } else if (t ~ /^--hostlist-exclude=/) {
                    sub(/^.*\//, "", t); lst = "exclude:" t
                } else if (t ~ /^--hostlist=/) {
                    sub(/^.*\//, "", t); lst = "list:" t
                } else if (t ~ /^--hostlist-domains=/) {
                    sub(/^--hostlist-domains=/, "", t); lst = "dom:" t
                } else if (t ~ /^--dpi-desync=/) {
                    sub(/^--dpi-desync=/, "", t); des = t
                } else if (t ~ /^--dpi-desync-fooling=/) {
                    sub(/^--dpi-desync-fooling=/, "", t); fl = t
                } else if (t ~ /^--dpi-desync-repeats=/) {
                    sub(/^--dpi-desync-repeats=/, "", t); rep = t
                }
            }
            if (flt == "" && des == "") next
            idx++
            line = sprintf("    #%d [%-10s]", idx, (flt ? flt : "all"))
            if (lst != "") line = line " " lst
            if (l7  != "") line = line " | l7=" l7
            if (des != "") line = line " | desync=" des
            if (fl  != "") line = line " | fooling=" fl
            if (rep != "") line = line " | rep=" rep
            print line
        }'

        if echo "$_cmd" | grep -q -- '--dpi-desync-fooling=ts'; then
            warn "Обнаружен --dpi-desync-fooling=ts (на Windows без TCP Timestamps возможен ERR_SSL_PROTOCOL_ERROR)."
        fi
    done

    hr
    _ip_cnt=0
    [ -f "$ZAPRET_IP_EXC" ] && _ip_cnt="$(grep -cvE '^[[:space:]]*(#|$)' "$ZAPRET_IP_EXC")"
    info "zapret-ip-exclude.txt         : ${_ip_cnt} активных строк"
    [ -f "$ZAPRET_HOST_EXC" ] && info "zapret-hosts-user-exclude.txt : $(grep -cvE '^[[:space:]]*(#|$)' "$ZAPRET_HOST_EXC") активных строк"
    [ -f "$ZAPRET_HOST_USR" ] && info "zapret-hosts-user.txt         : $(grep -cvE '^[[:space:]]*(#|$)' "$ZAPRET_HOST_USR") активных строк"
    if has_cmd nft && nft list set inet zapret nozapret >/dev/null 2>&1; then
        _noz_cnt="$(nft list set inet zapret nozapret 2>/dev/null | nft_elements_to_cidrs | wc -l | tr -d ' ')"
        info "nft inet zapret nozapret      : ${_noz_cnt} элементов в ядре"
        if [ "$_ip_cnt" -gt 0 ] && [ "$_noz_cnt" -lt $((_ip_cnt / 2)) ]; then
            warn "В файле ${_ip_cnt} IP/CIDR, а в ядре nozapret только ${_noz_cnt} — возможно, ipset не пересобрался при рестарте!"
        fi
    fi
}

diag_logs() {
    printf "\n${C_BOLD}[LOGS] Последние ошибки sing-box / Podkop / NetShift и Zapret${C_RST}\n"
    info "sing-box / podkop / netshift (error|warn|timeout|eof):"
    logread | grep -iE 'sing-box|podkop|netshift' | grep -iE 'error|warn|timeout|eof' | tail -n 20 | sed 's/^/  /'
    info "zapret / nfqws:"
    logread | grep -iE 'zapret|nfqws' | tail -n 12 | sed 's/^/  /'
}

diag_clash() {
    printf "\n${C_BOLD}[CLASH API] Активные ноды и задержки (%s)${C_RST}\n" "$CLASH_API"
    if ! has_cmd curl; then
        warn "curl не установлен."
        return
    fi
    _resp="$(curl -sS -m 3 "${CLASH_API}/proxies" 2>/dev/null)"
    if [ -z "$_resp" ]; then
        info "Clash API на ${CLASH_API} не отвечает (нормально для базового Podkop)."
        return
    fi
    if has_cmd jq; then
        echo "$_resp" | jq -r '
            .proxies as $p |
            $p | to_entries[] | select(.value.type == "Selector" or .value.type == "URLTest") |
            .value.now as $now |
            ($p[$now].history[-1].delay // "n/a") as $ms |
            "  \(.key) -> \($now // "none") (\($ms) ms)"
        ' 2>/dev/null
    elif has_cmd jsonfilter; then
        _now="$(echo "$_resp" | jsonfilter -e '@.proxies.*.now' 2>/dev/null | head -n 5 | tr '\n' ' ')"
        ok "Clash API отвечает. Активные выборы: ${_now:-н/д}"
    else
        ok "Clash API отвечает."
    fi
}

diag_all() {
    diag_dns
    diag_https
    diag_latency
    diag_conntrack
    diag_nfqws
    diag_clash
}

menu_diagnostics() {
    while true; do
        render_header
        printf "${C_BOLD}Диагностика:${C_RST}\n"
        printf "  1) Разделение DNS (FakeIP vs Direct/Zapret + AAAA)\n"
        printf "  2) Живые HTTPS-пробы по контурам\n"
        printf "  3) Пинг VPN-аутбаундов и прямой внешний IP\n"
        printf "  4) Проверка конкретного домена (DNS + curl + check_route)\n"
        printf "  5) 15-сек захват DNS-запросов устройства (LAN)\n"
        printf "  6) Срез conntrack (зависшие SYN_SENT)\n"
        printf "  7) Инспекция nfqws и списков исключений\n"
        printf "  8) Последние ошибки в логах (logread)\n"
        printf "  9) Статус Clash API и задержки URLTest (NetShift)\n"
        printf "  a) Запустить базовую диагностику разом\n"
        printf "  0) Назад\n"
        printf "\nВыбор: "
        read -r _ch
        case "$_ch" in
            1) diag_dns; pause ;;
            2) diag_https; pause ;;
            3) diag_latency; pause ;;
            4) diag_check_domain; pause ;;
            5) diag_dns_capture; pause ;;
            6) diag_conntrack; pause ;;
            7) diag_nfqws; pause ;;
            8) diag_logs; pause ;;
            9) diag_clash; pause ;;
            a|A) diag_all; pause ;;
            0) return ;;
            *) warn "Неверный выбор."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 3. Modification Tools Submenu
# ------------------------------------------------------------------------------

sync_silent() {
    extract_config_targets
    compute_zapret_diff
    apply_shielding 1
}

enable_cron_sync() {
    [ ! -x "$RGS_BIN" ] && self_install
    _min="15"
    [ "$(detect_proxy_pkg)" = "netshift" ] && _min="20"
    (crontab -l 2>/dev/null | grep -Ev '(rgs|cbou) sync'; echo "${_min} * * * * ${RGS_BIN} sync >/dev/null 2>&1") | crontab -
    /etc/init.d/cron enable >/dev/null 2>&1
    /etc/init.d/cron restart >/dev/null 2>&1
    ok "Cron настроен: запуск каждый час в :${_min} (${RGS_BIN} sync)."
}

tool_cron_sync() {
    printf "\n${C_BOLD}Синхронизация VPN-IP, подсетей, DNS + Cron${C_RST}\n"
    printf "  1) Выполнить синхронизацию сейчас (управляемый блок rgs-auto)\n"
    printf "  2) Включить почасовой cron (автоподстройка под Podkop/NetShift)\n"
    printf "  3) Отключить cron-синхронизацию\n"
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _c
    case "$_c" in
        1)
            extract_config_targets
            compute_zapret_diff
            apply_shielding 0
            ;;
        2) enable_cron_sync ;;
        3)
            (crontab -l 2>/dev/null | grep -Ev '(rgs|cbou) sync') | crontab -
            /etc/init.d/cron restart >/dev/null 2>&1
            ok "Cron-задача rgs sync удалена."
            ;;
        0) return ;;
    esac
}

add_domains_to_file() {
    _target_file="$1"
    shift
    mkdir -p "$(dirname "$_target_file")"
    touch "$_target_file"
    _changed=0
    for _raw in "$@"; do
        _dom="$(echo "$_raw" | tr 'A-Z' 'a-z' | sed 's|^https\?://||; s|/.*||')"
        [ -z "$_dom" ] && continue
        if grep -Fqx "$_dom" "$_target_file" 2>/dev/null; then
            info "Уже в списке ($(basename "$_target_file")): ${_dom}"
        else
            # Insert before managed block if present, else append
            if grep -q '^# >>> rgs-auto-begin' "$_target_file" 2>/dev/null; then
                awk -v dom="$_dom" '
                    !ins && /^# >>> rgs-auto-begin/ { print dom; print ""; ins=1 }
                    { print }
                ' "$_target_file" > "${RGS_TMP}/ins.tmp" && mv "${RGS_TMP}/ins.tmp" "$_target_file"
            else
                echo "$_dom" >> "$_target_file"
            fi
            ok "Добавлен в $(basename "$_target_file"): ${_dom}"
            _changed=1
        fi
    done
    [ "$_changed" -eq 1 ] && zapret_restart
    if has_cmd curl; then
        for _raw in "$@"; do
            _dom="$(echo "$_raw" | tr 'A-Z' 'a-z' | sed 's|^https\?://||; s|/.*||')"
            [ -z "$_dom" ] && continue
            _code="$(curl -4 -sS -o /dev/null -m 5 -w '%{http_code}' "https://${_dom}" 2>/dev/null)"
            info "Проверка https://${_dom} -> HTTP ${_code:-000}"
        done
    fi
}

dedup_single_file() {
    _f="$1"
    [ -f "$_f" ] || return 1
    _before="$(wc -l < "$_f" | tr -d ' ')"
    awk '
        {
            sub(/[[:space:]]+$/, "")
            if ($0 == "") {
                if (!prev_blank) { print ""; prev_blank=1 }
                next
            }
            prev_blank=0
            if ($0 ~ /^[[:space:]]*#/) { print; next }
            if (!seen[$0]++) print
        }
    ' "$_f" > "${RGS_TMP}/dedup.tmp"
    _after="$(wc -l < "${RGS_TMP}/dedup.tmp" | tr -d ' ')"
    if [ "$_after" -lt "$_before" ]; then
        mv "${RGS_TMP}/dedup.tmp" "$_f"
        ok "$(basename "$_f"): было ${_before} строк -> стало ${_after} (убрано $((_before - _after)))."
        return 0
    else
        rm -f "${RGS_TMP}/dedup.tmp"
        info "$(basename "$_f"): дублей и лишних пустых строк не найдено (${_before} строк)."
        return 1
    fi
}

tool_dedup_lists() {
    printf "\n${C_BOLD}Дедупликация и чистка списков Zapret${C_RST}\n"
    backup_zapret_lists
    _any=0
    dedup_single_file "$ZAPRET_IP_EXC" && _any=1
    dedup_single_file "$ZAPRET_HOST_EXC" && _any=1
    [ -f "$ZAPRET_HOST_USR" ] && dedup_single_file "$ZAPRET_HOST_USR" && _any=1
    [ "$_any" -eq 1 ] && zapret_restart
}

tool_domain_manage() {
    printf "\n${C_BOLD}Управление доменами Zapret${C_RST}\n"
    printf "  1) Добавить домен(ы) в ИСКЛЮЧЕНИЯ (zapret-hosts-user-exclude.txt)\n"
    printf "  2) Добавить домен(ы) в ХОСТЛИСТ   (zapret-hosts-user.txt)\n"
    printf "  3) Показать последние 15 строк exclude / user hostlist\n"
    printf "  4) Удалить домен из zapret-hosts-user-exclude.txt\n"
    printf "  5) Почистить дубли и пустые строки в списках Zapret\n"
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _dch
    case "$_dch" in
        1)
            printf "Введите один или несколько доменов через пробел: "
            read -r _doms
            # shellcheck disable=SC2086
            [ -n "$_doms" ] && add_domains_to_file "$ZAPRET_HOST_EXC" $_doms
            ;;
        2)
            printf "Введите один или несколько доменов через пробел: "
            read -r _doms
            # shellcheck disable=SC2086
            [ -n "$_doms" ] && add_domains_to_file "$ZAPRET_HOST_USR" $_doms
            ;;
        3)
            info "--- zapret-hosts-user-exclude.txt (последние 15) ---"
            [ -f "$ZAPRET_HOST_EXC" ] && tail -n 15 "$ZAPRET_HOST_EXC" || warn "Файл не найден."
            info "--- zapret-hosts-user.txt (последние 15) ---"
            [ -f "$ZAPRET_HOST_USR" ] && tail -n 15 "$ZAPRET_HOST_USR" || warn "Файл не найден."
            ;;
        4)
            printf "Введите точный домен для удаления: "
            read -r _dom
            if [ -n "$_dom" ] && [ -f "$ZAPRET_HOST_EXC" ]; then
                backup_zapret_lists
                grep -Fvx "$_dom" "$ZAPRET_HOST_EXC" > "${RGS_TMP}/hosts.clean" && mv "${RGS_TMP}/hosts.clean" "$ZAPRET_HOST_EXC"
                ok "Домен ${_dom} удалён."
                zapret_restart
            fi
            ;;
        5) tool_dedup_lists ;;
        0) return ;;
    esac
}

tool_fooling_toggle() {
    printf "\n${C_BOLD}Переключатель fooling (ts <-> badseq) — фикс Windows ERR_SSL_PROTOCOL_ERROR${C_RST}\n"
    if [ ! -f "$ZAPRET_CFG" ]; then
        warn "Файл ${ZAPRET_CFG} не найден."
        return
    fi
    _ts_cnt="$(grep -c -- '--dpi-desync-fooling=ts' "$ZAPRET_CFG" 2>/dev/null)"
    _bs_cnt="$(grep -c -- '--dpi-desync-fooling=badseq' "$ZAPRET_CFG" 2>/dev/null)"
    info "В /opt/zapret/config сейчас: fooling=ts (${_ts_cnt} стр.) | fooling=badseq (${_bs_cnt} стр.)"
    printf "\n  1) Заменить fooling=ts -> fooling=badseq (с бэкапом)\n"
    printf "  2) Вернуть fooling=badseq -> fooling=ts (с бэкапом)\n"
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _ft
    case "$_ft" in
        1)
            backup_zapret_lists
            sed -i 's|--dpi-desync-fooling=ts|--dpi-desync-fooling=badseq|g' "$ZAPRET_CFG"
            ok "Заменено ts -> badseq."
            zapret_restart
            ;;
        2)
            backup_zapret_lists
            sed -i 's|--dpi-desync-fooling=badseq|--dpi-desync-fooling=ts|g' "$ZAPRET_CFG"
            ok "Заменено badseq -> ts."
            zapret_restart
            ;;
        0) return ;;
    esac
}

tool_ipv6_hygiene() {
    _act="$1"
    _ra="$(uci -q get dhcp.lan.ra)"
    _d6="$(uci -q get dhcp.lan.dhcpv6)"
    _ndp="$(uci -q get dhcp.lan.ndp)"
    _ula="$(uci -q get network.globals.ula_prefix)"
    _fa="$(uci -q get dhcp.@dnsmasq[0].filter_aaaa)"

    if [ "$_act" = "status" ]; then
        printf "  dhcp.lan.ra         = %s\n" "${_ra:-default}"
        printf "  dhcp.lan.dhcpv6     = %s\n" "${_d6:-default}"
        printf "  dhcp.lan.ndp        = %s\n" "${_ndp:-default}"
        printf "  ula_prefix          = %s\n" "${_ula:-удалён}"
        printf "  dnsmasq.filter_aaaa = %s\n" "${_fa:-0}"
        return
    fi

    if [ "$_act" = "on" ]; then
        uci set dhcp.lan.ra='disabled'
        uci set dhcp.lan.dhcpv6='disabled'
        uci set dhcp.lan.ndp='disabled'
        uci -q delete network.globals.ula_prefix
        uci set dhcp.@dnsmasq[0].filter_aaaa='1'
        uci commit dhcp
        uci commit network
        /etc/init.d/odhcpd restart >/dev/null 2>&1
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        /etc/init.d/network reload >/dev/null 2>&1
        ok "IPv6/Android-гигиена применена (RA/DHCPv6/NDP отключены, filter_aaaa=1, network reload)."
        return
    fi

    if [ "$_act" = "off" ]; then
        uci set dhcp.lan.ra='server'
        uci set dhcp.lan.dhcpv6='server'
        uci set dhcp.lan.ndp='disabled'
        uci set dhcp.@dnsmasq[0].filter_aaaa='0'
        uci commit dhcp
        uci commit network
        /etc/init.d/odhcpd restart >/dev/null 2>&1
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        /etc/init.d/network reload >/dev/null 2>&1
        ok "Штатные настройки IPv6 LAN и AAAA возвращены."
        return
    fi

    printf "\n${C_BOLD}IPv6 / Android-гигиена (устранение таймаутов SLAAC/AAAA)${C_RST}\n"
    tool_ipv6_hygiene status
    printf "\n  1) Применить чистый IPv4-профиль (отключить RA/DHCPv6/NDP + filter_aaaa=1)\n"
    printf "  2) Откатить (вернуть RA/DHCPv6 server + filter_aaaa=0)\n"
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _ich
    case "$_ich" in
        1) tool_ipv6_hygiene on ;;
        2) tool_ipv6_hygiene off ;;
        0) return ;;
    esac
}

tool_quic_block() {
    _act="$1"
    _arg="$2"
    _cur="$(uci -q get firewall.rgs_quic_rule.target)"
    _doms="$(uci -q get dhcp.rgs_quic_dns.domain)"

    if [ "$_act" = "status" ]; then
        if [ "$_cur" = "REJECT" ] || [ "$_cur" = "DROP" ]; then
            _qcnt=0
            if has_cmd nft && nft list set inet fw4 rgs_quic_block >/dev/null 2>&1; then
                _qcnt="$(nft list set inet fw4 rgs_quic_block 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | wc -l | tr -d ' ')"
            fi
            ok "Точечная блокировка QUIC (UDP 443 REJECT): включена (в ядре: ${_qcnt} IP)."
            info "Домены в nftset : ${_doms:-нет}"
        else
            info "Точечная блокировка QUIC (UDP 443): отключена."
        fi
        return
    fi

    if [ "$_act" = "on" ]; then
        if ! dnsmasq -v 2>/dev/null | grep -q 'nftset'; then
            fail "Установленный dnsmasq не поддерживает nftset (нужен dnsmasq-full)."
            return 1
        fi
        uci -q delete firewall.rgs_block_quic
        uci set firewall.rgs_quic_set=ipset
        uci set firewall.rgs_quic_set.name='rgs_quic_block'
        uci set firewall.rgs_quic_set.match='dest_ip'
        uci set firewall.rgs_quic_set.family='ipv4'
        uci set firewall.rgs_quic_set.timeout='3600'

        uci set firewall.rgs_quic_rule=rule
        uci set firewall.rgs_quic_rule.name='Block-QUIC-Selective'
        uci set firewall.rgs_quic_rule.src='lan'
        uci set firewall.rgs_quic_rule.dest='wan'
        uci set firewall.rgs_quic_rule.proto='udp'
        uci set firewall.rgs_quic_rule.dest_port='443'
        uci set firewall.rgs_quic_rule.ipset='rgs_quic_block'
        uci set firewall.rgs_quic_rule.target='REJECT'
        uci commit firewall

        uci set dhcp.rgs_quic_dns=ipset
        uci -q delete dhcp.rgs_quic_dns.name
        uci add_list dhcp.rgs_quic_dns.name='rgs_quic_block'
        uci set dhcp.rgs_quic_dns.table_family='inet'
        if [ -z "$(uci -q get dhcp.rgs_quic_dns.domain)" ]; then
            uci add_list dhcp.rgs_quic_dns.domain='googlevideo.com'
        fi
        uci commit dhcp

        /etc/init.d/firewall reload >/dev/null 2>&1
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        ok "Точечная блокировка QUIC включена для: $(uci -q get dhcp.rgs_quic_dns.domain)"
        return
    fi

    if [ "$_act" = "off" ]; then
        uci -q delete firewall.rgs_block_quic
        uci -q delete firewall.rgs_quic_rule
        uci -q delete firewall.rgs_quic_set
        uci commit firewall
        uci -q delete dhcp.rgs_quic_dns
        uci commit dhcp
        /etc/init.d/firewall reload >/dev/null 2>&1
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        ok "Точечная блокировка QUIC отключена."
        return
    fi

    if [ "$_act" = "add" ] && [ -n "$_arg" ]; then
        _d="$(echo "$_arg" | tr 'A-Z' 'a-z' | sed 's|^https\?://||; s|/.*||')"
        [ -z "$_cur" ] && tool_quic_block on
        uci -q del_list dhcp.rgs_quic_dns.domain="$_d"
        uci add_list dhcp.rgs_quic_dns.domain="$_d"
        uci commit dhcp
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        ok "Домен ${_d} добавлен в точечную блокировку QUIC."
        return
    fi

    if [ "$_act" = "del" ] && [ -n "$_arg" ]; then
        _d="$(echo "$_arg" | tr 'A-Z' 'a-z' | sed 's|^https\?://||; s|/.*||')"
        uci -q del_list dhcp.rgs_quic_dns.domain="$_d"
        uci commit dhcp
        /etc/init.d/dnsmasq restart >/dev/null 2>&1
        ok "Домен ${_d} удалён из точечной блокировки QUIC."
        return
    fi

    printf "\n${C_BOLD}Точечная блокировка QUIC (dnsmasq nftset -> fw4 UDP 443 REJECT)${C_RST}\n"
    tool_quic_block status
    printf "\n  1) Включить (по умолчанию: googlevideo.com — не трогает OAuth)\n"
    printf "  2) Отключить и удалить правила\n"
    printf "  3) Добавить домен в список блокировки QUIC\n"
    printf "  4) Удалить домен из списка блокировки QUIC\n"
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _qch
    case "$_qch" in
        1) tool_quic_block on ;;
        2) tool_quic_block off ;;
        3)
            printf "Введите домен (например, googlevideo.com): "
            read -r _d
            [ -n "$_d" ] && tool_quic_block add "$_d"
            ;;
        4)
            printf "Введите домен для удаления: "
            read -r _d
            [ -n "$_d" ] && tool_quic_block del "$_d"
            ;;
        0) return ;;
    esac
}

tool_direct_bypass() {
    _act="$1"
    if [ -z "$_act" ]; then
        if [ -f "$RGS_BYPASS_STATE" ]; then
            _act="off"
        else
            _act="on"
        fi
    fi

    if [ "$_act" = "on" ]; then
        if [ -f "$RGS_BYPASS_STATE" ]; then
            warn "Режим Direct Bypass уже активен."
            return
        fi
        : > "$RGS_BYPASS_STATE"
        _pkg="$(detect_proxy_pkg)"
        if [ "$_pkg" = "podkop" ] && is_running sing-box && [ -x /etc/init.d/podkop ]; then
            echo "podkop" >> "$RGS_BYPASS_STATE"
            /etc/init.d/podkop stop >/dev/null 2>&1
        elif [ "$_pkg" = "netshift" ] && is_running sing-box && [ -x /etc/init.d/netshift ]; then
            echo "netshift" >> "$RGS_BYPASS_STATE"
            /etc/init.d/netshift stop >/dev/null 2>&1
        fi
        if is_running nfqws && [ -x /etc/init.d/zapret ]; then
            echo "zapret" >> "$RGS_BYPASS_STATE"
            /etc/init.d/zapret stop >/dev/null 2>&1
        fi
        [ -x /etc/init.d/dnsmasq ] && /etc/init.d/dnsmasq reload >/dev/null 2>&1
        warn "РЕЖИМ DIRECT BYPASS ВКЛЮЧЁН: весь трафик идёт напрямую в WAN."
        info "Чтобы вернуть всё обратно, запустите: rgs bypass off (или выберите этот пункт повторно)."
    elif [ "$_act" = "off" ]; then
        if [ ! -f "$RGS_BYPASS_STATE" ]; then
            info "Режим Direct Bypass не активен."
            return
        fi
        while read -r _svc; do
            [ -z "$_svc" ] && continue
            if [ -x "/etc/init.d/${_svc}" ]; then
                info "Запуск ${_svc}..."
                "/etc/init.d/${_svc}" start >/dev/null 2>&1
            fi
        done < "$RGS_BYPASS_STATE"
        rm -f "$RGS_BYPASS_STATE"
        [ -x /etc/init.d/dnsmasq ] && /etc/init.d/dnsmasq reload >/dev/null 2>&1
        ok "Обходы восстановлены — режим Direct Bypass выключен."
    fi
}

tool_bootstrap() {
    printf "\n${C_BOLD}=== Мастер первичной настройки (rgs bootstrap) ===${C_RST}\n"
    info "Будут выполнены: установка /usr/bin/rgs -> IPv6/Android-гигиена -> экранирование Zapret -> cron -> diag."
    if [ -t 0 ] && [ "${1:-}" != "-y" ]; then
        printf "Продолжить? [y/N]: "
        read -r _ans
        case "$_ans" in
            y|Y|д|Д) ;;
            *) info "Отменено."; return ;;
        esac
    fi
    self_install
    tool_ipv6_hygiene on
    extract_config_targets
    compute_zapret_diff
    apply_shielding 0
    enable_cron_sync
    diag_all
    ok "Первичная настройка RouteGuard завершена."
}

clean_restart_stack() {
    _pkg="$(detect_proxy_pkg)"
    if [ "$_pkg" = "podkop" ] && [ -x /etc/init.d/podkop ]; then
        info "Перезапуск Podkop..."
        /etc/init.d/podkop restart >/dev/null 2>&1
    elif [ "$_pkg" = "netshift" ] && [ -x /etc/init.d/netshift ]; then
        info "Перезапуск NetShift..."
        /etc/init.d/netshift restart >/dev/null 2>&1
    fi
    zapret_restart
    if [ -x /etc/init.d/dnsmasq ]; then
        /etc/init.d/dnsmasq reload >/dev/null 2>&1
        ok "dnsmasq перезагружен."
    fi
}

tool_service_ops() {
    _pkg="$(detect_proxy_pkg)"
    printf "\n${C_BOLD}Обслуживание и перезапуск связки${C_RST}\n"
    printf "  1) Чистый перезапуск всей связки (Proxy + Zapret + dnsmasq)\n"
    if [ -f "$RGS_BYPASS_STATE" ]; then
        printf "  2) ${C_GRN}ВЫКЛЮЧИТЬ режим Direct Bypass (вернуть обходы)${C_RST}\n"
    else
        printf "  2) ${C_YLW}ВКЛЮЧИТЬ аварийный Direct Bypass (всё напрямую в WAN)${C_RST}\n"
    fi
    if [ "$_pkg" = "podkop" ]; then
        printf "  3) Обновить списки Podkop (list_update) + перезапуск\n"
    elif [ "$_pkg" = "netshift" ]; then
        printf "  3) Горячее обновление подписок NetShift + rgs sync\n"
        printf "  4) Аварийно снять kill switch NetShift (block_leaks=0)\n"
    fi
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _sch
    case "$_sch" in
        1) clean_restart_stack ;;
        2) tool_direct_bypass ;;
        3)
            if [ "$_pkg" = "podkop" ] && [ -x /usr/bin/podkop ]; then
                info "Обновление списков Podkop..."
                /usr/bin/podkop list_update
                clean_restart_stack
            elif [ "$_pkg" = "netshift" ] && [ -x /usr/bin/netshift ]; then
                info "Обновление подписок NetShift..."
                /usr/bin/netshift subscription_update
                extract_config_targets
                compute_zapret_diff
                apply_shielding 0
            fi
            ;;
        4)
            if [ "$_pkg" = "netshift" ]; then
                uci set netshift.settings.block_leaks='0'
                uci commit netshift
                /etc/init.d/netshift restart >/dev/null 2>&1
                ok "Kill switch NetShift (block_leaks) отключён."
            fi
            ;;
        0) return ;;
    esac
}

tool_backups() {
    ensure_dirs
    printf "\n${C_BOLD}Резервные копии Zapret (%s)${C_RST}\n" "$RGS_BACKUP_DIR"
    ls -1t "$RGS_BACKUP_DIR" 2>/dev/null | head -n 12 | sed 's/^/  /'
    printf "\n  1) Создать бэкап сейчас (списки + /opt/zapret/config)\n"
    printf "  2) Восстановить последний бэкап zapret-ip-exclude.txt\n"
    printf "  3) Восстановить последний бэкап zapret-hosts-user-exclude.txt\n"
    printf "  4) Восстановить последний бэкап /opt/zapret/config\n"
    printf "  0) Назад\n"
    printf "\nВыбор: "
    read -r _bch
    case "$_bch" in
        1) backup_zapret_lists ;;
        2)
            _last="$(ls -1t "${RGS_BACKUP_DIR}"/zapret-ip-exclude.*.bak 2>/dev/null | head -n1)"
            if [ -n "$_last" ]; then
                cp "$_last" "$ZAPRET_IP_EXC"
                ok "Восстановлено из $(basename "$_last")."
                zapret_restart
            else
                warn "Бэкапы zapret-ip-exclude не найдены."
            fi
            ;;
        3)
            _last="$(ls -1t "${RGS_BACKUP_DIR}"/zapret-hosts-user-exclude.*.bak 2>/dev/null | head -n1)"
            if [ -n "$_last" ]; then
                cp "$_last" "$ZAPRET_HOST_EXC"
                ok "Восстановлено из $(basename "$_last")."
                zapret_restart
            else
                warn "Бэкапы zapret-hosts-user-exclude не найдены."
            fi
            ;;
        4)
            _last="$(ls -1t "${RGS_BACKUP_DIR}"/zapret-config.*.bak 2>/dev/null | head -n1)"
            if [ -n "$_last" ]; then
                cp "$_last" "$ZAPRET_CFG"
                ok "Восстановлено из $(basename "$_last")."
                zapret_restart
            else
                warn "Бэкапы /opt/zapret/config не найдены."
            fi
            ;;
        0) return ;;
    esac
}

menu_tools() {
    while true; do
        render_header
        printf "${C_BOLD}Утилиты правки:${C_RST}\n"
        printf "  1) Синхронизация VPN-IP / подсетей / DNS и Cron\n"
        printf "  2) Управление доменами Zapret (exclude / hostlist / дедупликация)\n"
        printf "  3) Переключатель fooling (ts <-> badseq, фикс Windows SSL)\n"
        printf "  4) IPv6 / Android-гигиена (RA / DHCPv6 / filter_aaaa)\n"
        printf "  5) Точечная блокировка QUIC по доменам (dnsmasq nftset)\n"
        printf "  6) Обслуживание, перезапуск и аварийный Direct Bypass\n"
        printf "  7) Резервные копии и откат Zapret\n"
        printf "  8) Мастер первичной настройки (под чистый роутер)\n"
        printf "  0) Назад\n"
        printf "\nВыбор: "
        read -r _ch
        case "$_ch" in
            1) tool_cron_sync; pause ;;
            2) tool_domain_manage; pause ;;
            3) tool_fooling_toggle; pause ;;
            4) tool_ipv6_hygiene; pause ;;
            5) tool_quic_block; pause ;;
            6) tool_service_ops; pause ;;
            7) tool_backups; pause ;;
            8) tool_bootstrap; pause ;;
            0) return ;;
            *) warn "Неверный выбор."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 4. FAQ Submenu
# ------------------------------------------------------------------------------

menu_faq() {
    while true; do
        render_header
        printf "${C_BOLD}FAQ по инструментам связки:${C_RST}\n"
        printf "  1) Podkop / NetShift и FakeIP (198.18.0.0/15)\n"
        printf "  2) Zapret (nfqws), POSTNAT=1 и FLOWOFFLOAD=none\n"
        printf "  3) Зачем экранировать аутбаунды, подсети и DNS (блок rgs-auto)\n"
        printf "  4) IPv6 / Android-гигиена и Windows ERR_SSL_PROTOCOL_ERROR\n"
        printf "  0) Назад\n"
        printf "\nВыбор: "
        read -r _fch
        case "$_fch" in
            1)
                cat << 'EOF'

[Podkop / NetShift + FakeIP]
- Podkop и NetShift управляют sing-box на OpenWrt для селективной маршрутизации.
- FakeIP (198.18.0.0/15) подменяет DNS-ответы для туннельных доменов мгновенно,
  чтобы sing-box маршрутизировал их по домену без ожидания внешнего DNS.
- NetShift дополнительно поддерживает Subscription URL, URLTest/Selector и Clash API (:9090).
EOF
                pause ;;
            2)
                cat << 'EOF'

[Zapret (nfqws), POSTNAT=1 и FLOWOFFLOAD=none]
- nfqws работает через ядерную очередь NFQUEUE и модифицирует первые пакеты TCP/UDP.
- POSTNAT=1 нужен, чтобы Zapret корректно обрабатывал исходящий NAT-трафик роутера.
- FLOWOFFLOAD=none обязателен при классическом NFQUEUE, иначе аппаратное/программное
  ускорение пропустит пакеты мимо nfqws и десинк перестанет срабатывать.
EOF
                pause ;;
            3)
                cat << 'EOF'

[Экранирование и управляемый блок rgs-auto]
- Catch-all стратегии Zapret (--filter-tcp=80,443) трогают весь исходящий трафик.
- RouteGuard выделяет в файлах Zapret управляемый блок (# >>> rgs-auto-begin ... end):
  всё, что вне блока — ваши ручные записи, их скрипт не трогает.
- Внутри блока автоматически поддерживаются актуальные IP VPN-серверов, DoH/bootstrap DNS,
  пул 198.18.0.0/15, скомпилированные подсети из nftables и туннельные домены.
EOF
                pause ;;
            4)
                cat << 'EOF'

[IPv6 / Android-гигиена и Windows SSL]
- Если провайдер не отдаёт полноценный IPv6, но на LAN включены RA/ULA и dnsmasq
  отдаёт AAAA-записи, Android-смартфоны ждут таймаут IPv6 по 3-8 секунд.
  Решение: «Утилиты правки -> IPv6 / Android-гигиена».
- Если на Windows браузер ловит ERR_SSL_PROTOCOL_ERROR на сайтах через Zapret,
  причина обычно в --dpi-desync-fooling=ts при выключенных TCP Timestamps в Windows.
  Решение: «Утилиты правки -> Переключатель fooling (ts -> badseq)» или на Windows:
  netsh int tcp set global timestamps=enabled
EOF
                pause ;;
            0) return ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Install / Uninstall
# ------------------------------------------------------------------------------

self_install() {
    _src="$0"
    if [ ! -f "$_src" ]; then
        fail "Не удалось определить путь к текущему скрипту."
        return 1
    fi
    if [ "$_src" != "$RGS_BIN" ]; then
        cp "$_src" "$RGS_BIN" && chmod +x "$RGS_BIN"
    else
        chmod +x "$RGS_BIN"
    fi
    rm -f /usr/bin/cbou /tmp/cbou.sh 2>/dev/null
    ok "RouteGuard установлен в ${RGS_BIN}. Запуск командой: rgs"
}

self_uninstall() {
    printf "Удалить %s и убрать задачу cron? (бэкапы сохранятся) [y/N]: " "$RGS_BIN"
    read -r _ans
    case "$_ans" in
        y|Y|д|Д)
            (crontab -l 2>/dev/null | grep -Ev '(rgs|cbou) sync') | crontab -
            /etc/init.d/cron restart >/dev/null 2>&1
            rm -f "$RGS_BIN" "$RGS_BYPASS_STATE"
            rm -rf "$RGS_TMP"
            ok "RouteGuard (rgs) удалён."
            exit 0
            ;;
        *) info "Отменено." ;;
    esac
}

# ------------------------------------------------------------------------------
# Main Menu & CLI Entrypoint
# ------------------------------------------------------------------------------

main_menu() {
    while true; do
        render_header
        printf "${C_BOLD}Главное меню:${C_RST}\n"
        printf "  1) Аудит конфигов и экранирование в Zapret (блок rgs-auto)\n"
        printf "  2) Диагностика (DNS / HTTPS / ping / check / capture / conntrack / logs / Clash)\n"
        printf "  3) Утилиты правки (Sync+Cron / Домены / fooling / IPv6 / Bypass / Бэкапы / Bootstrap)\n"
        printf "  4) FAQ по инструментам\n"
        printf "\n"
        printf "  i) Установить команду rgs в /usr/bin/rgs\n"
        printf "  r) Удалить RouteGuard (rgs)\n"
        printf "  0) Выход\n"
        printf "\nВыбор: "
        read -r _choice
        case "$_choice" in
            1) run_audit interactive; pause ;;
            2) menu_diagnostics ;;
            3) menu_tools ;;
            4) menu_faq ;;
            i|I) self_install; pause ;;
            r|R) self_uninstall; pause ;;
            0) exit 0 ;;
            *) warn "Неверный выбор."; sleep 1 ;;
        esac
    done
}

case "${1:-}" in
    "")         main_menu ;;
    audit)      run_audit readonly ;;
    shield)     run_audit auto-shield ;;
    sync)       sync_silent ;;
    diag)       diag_all ;;
    ping)       diag_latency ;;
    check)      shift; diag_check_domain "$1" ;;
    logs)       diag_logs ;;
    exc)        shift; add_domains_to_file "$ZAPRET_HOST_EXC" "$@" ;;
    add)        shift; add_domains_to_file "$ZAPRET_HOST_USR" "$@" ;;
    dedup)      tool_dedup_lists ;;
    ipv6)       shift; tool_ipv6_hygiene "${1:-status}" ;;
    quic)       shift; tool_quic_block "${1:-status}" "$2" ;;
    bypass)     shift; tool_direct_bypass "$1" ;;
    bootstrap)  shift; tool_bootstrap "$1" ;;
    restart)    clean_restart_stack ;;
    install)    self_install ;;
    -h|--help|help)
        cat << EOF
RouteGuard v${RGS_VERSION} (rgs) — OpenWrt Proxy <-> Zapret Guard
Использование:
  rgs                       — интерактивное меню
  rgs audit                 — разовый аудит конфигов (только чтение)
  rgs shield                — аудит + синхронизация управляемого блока rgs-auto
  rgs sync                  — тихая синхронизация IP/подсетей/DNS (для cron)
  rgs diag                  — полная one-shot диагностика
  rgs ping                  — прямой внешний IP + пинг всех VPN-аутбаундов
  rgs check <домен>         — DNS + curl -I + NetShift check_route для домена
  rgs logs                  — последние ошибки sing-box/Podkop/NetShift и Zapret
  rgs exc <д1> [д2 ...]     — добавить домен(ы) в zapret-hosts-user-exclude.txt
  rgs add <д1> [д2 ...]     — добавить домен(ы) в zapret-hosts-user.txt
  rgs dedup                 — почистить дубли и пустые строки в списках Zapret
  rgs ipv6 on|off|status    — управление профилем IPv6 / Android
  rgs quic on|off|status|add|del — точечная блокировка QUIC по доменам (nftset)
  rgs bypass [on|off]       — аварийный Direct Bypass (всё напрямую в WAN)
  rgs bootstrap [-y]        — мастер первичной настройки на чистом роутере
  rgs restart               — чистый перезапуск связки (Proxy + Zapret + dnsmasq)
  rgs install               — установить в /usr/bin/rgs
EOF
        ;;
    *)
        fail "Неизвестная команда: $1 (используйте: rgs --help)"
        exit 1
        ;;
esac