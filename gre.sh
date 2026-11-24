#!/usr/bin/env bash
# GRE Relay v2 (fixed) - TCP (+optional UDP), correct MSS clamp, scoped INVALID drop,
# FORWARD/INPUT rules, GRE source lock, sysctl restore, systemd persistence.
#
# Usage:
#   Setup:      sudo bash gre.sh
#   Apply saved config (used by systemd): sudo bash gre.sh --apply
#   Stop (keep config):                   sudo bash gre.sh --stop
#   Uninstall (remove everything):        sudo bash gre.sh --uninstall

set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

TUN=vatan-m2
OWNER=gre-simple-v1
MTU=1420
MSS=$((MTU - 40))          # IPv4(20)+TCP(20) headers -> 1380
TXQ=1000

CONF_DIR=/etc/gre-simple
CONF=$CONF_DIR/config.env
STATE=$CONF_DIR/sysctl.state
SELF_INSTALL=/usr/local/sbin/gre-simple.sh
UNIT=/etc/systemd/system/gre-simple.service
LOCK=/run/gre-simple.lock

TX=0
LOCATION=; IP_IRAN=; IP_FOREIGN=; CLIENT=; BIND_MODE=2
TUNNEL_PORTS=; MANAGEMENT=22; UDP_TOO=n
declare -a TPORTS=() ADMIN=() PROTOS=(tcp)

ipt() { iptables -w 10 "$@"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

pget() { cat "/proc/sys/$1" 2>/dev/null || true; }
pset() { if [[ -w /proc/sys/$1 ]]; then printf '%s' "$2" > "/proc/sys/$1"; else return 1; fi; }

ipv4() {
    local v=$1 n
    local -a parts
    [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a parts <<< "$v"
    for n in "${parts[@]}"; do
        [[ ${#n} -le 3 && ( $n == 0 || $n != 0* ) ]] && ((10#$n<=255)) || return 1
    done
    ((parts[0]>0 && parts[0]<224 && parts[0]!=127))
}

validate_ports() {
    local list=$1 item p1 p2 slots=0
    [[ $list =~ ^[1-9][0-9]{0,4}(:[1-9][0-9]{0,4})?(,[1-9][0-9]{0,4}(:[1-9][0-9]{0,4})?)*$ ]] || return 1
    IFS=, read -r -a TPORTS <<< "$list"
    for item in "${TPORTS[@]}"; do
        if [[ $item == *:* ]]; then
            p1=${item%:*}; p2=${item#*:}
            ((p1>=1 && p2<=65535 && p1<p2)) || return 1
            slots=$((slots + 2))
        else
            ((item<=65535)) || return 1
            slots=$((slots + 1))
        fi
    done
    ((slots <= 15))
}

validate_config() {
    [[ $LOCATION == 1 || $LOCATION == 2 ]] || die 'Invalid location.'
    ipv4 "$IP_IRAN" && ipv4 "$IP_FOREIGN" && [[ $IP_IRAN != "$IP_FOREIGN" ]] || die 'Invalid endpoint IPs.'

    PROTOS=(tcp)
    if [[ $UDP_TOO == y ]]; then PROTOS+=(udp); fi

    if [[ $LOCATION == 1 ]]; then
        ipv4 "$CLIENT" || die 'Invalid client-facing IP.'
        [[ $BIND_MODE == 1 || $BIND_MODE == 2 ]] || die 'Invalid bind mode.'
        validate_ports "$TUNNEL_PORTS" || die 'Invalid port list (max 15 multiport slots).'
        [[ $MANAGEMENT =~ ^[1-9][0-9]{0,4}(,[1-9][0-9]{0,4})*$ ]] || die 'Invalid management port list.'
        IFS=, read -r -a ADMIN <<< "$MANAGEMENT"
        local admin_p t_item p1 p2
        for admin_p in "${ADMIN[@]}"; do
            ((admin_p>=1 && admin_p<=65535)) || die "Invalid admin port: $admin_p"
            for t_item in "${TPORTS[@]}"; do
                if [[ $t_item == *:* ]]; then
                    p1=${t_item%:*}; p2=${t_item#*:}
                    if ((admin_p >= p1 && admin_p <= p2)); then die "Admin port $admin_p overlaps tunnel range $t_item"; fi
                else
                    if ((admin_p == t_item)); then die "Admin port $admin_p cannot also be a tunnel port!"; fi
                fi
            done
        done
    fi
}

tun_is_ours() {
    [[ -e /sys/class/net/$TUN ]] && [[ $(cat "/sys/class/net/$TUN/ifalias" 2>/dev/null || true) == "$OWNER" ]]
}

# ---------------------------------------------------------------- cleanup
cleanup_rules() {
    local force=${1:-}
    set +e
    local t c

    while ipt -t nat    -D PREROUTING  -m comment --comment "$OWNER" -j VGS_DNAT    2>/dev/null; do :; done
    while ipt -t nat    -D POSTROUTING -m comment --comment "$OWNER" -j VGS_SNAT    2>/dev/null; do :; done
    while ipt -t mangle -D PREROUTING  -m comment --comment "$OWNER" -j VGS_DROP    2>/dev/null; do :; done
    while ipt -t mangle -D PREROUTING  -m comment --comment "$OWNER" -j VGS_MSS_IN  2>/dev/null; do :; done
    while ipt -t mangle -D POSTROUTING -m comment --comment "$OWNER" -j VGS_MSS_OUT 2>/dev/null; do :; done
    while ipt -t filter -D FORWARD     -m comment --comment "$OWNER" -j VGS_FWD     2>/dev/null; do :; done
    while ipt -t filter -D INPUT       -m comment --comment "$OWNER" -j VGS_INPUT   2>/dev/null; do :; done

    for pair in 'nat VGS_DNAT' 'nat VGS_SNAT' 'mangle VGS_DROP' 'mangle VGS_MSS_IN' \
                'mangle VGS_MSS_OUT' 'filter VGS_FWD' 'filter VGS_INPUT'; do
        read -r t c <<< "$pair"
        ipt -t "$t" -F "$c" 2>/dev/null
        ipt -t "$t" -X "$c" 2>/dev/null
    done

    # Only delete the interface if it is really ours (or during rollback of our own creation)
    if [[ -e /sys/class/net/$TUN ]]; then
        if [[ $force == force ]] || tun_is_ours; then
            ip link del dev "$TUN" 2>/dev/null
        else
            warn "Interface $TUN exists but is not owned by this script; left untouched."
        fi
    fi
    return 0
}

# ---------------------------------------------------------------- sysctl state
save_state() {
    if [[ -f $STATE ]]; then return 0; fi
    mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
    {
        printf 'S_WAN=%s\n'     "$WAN"
        printf 'S_IPFWD=%s\n'   "$(pget net/ipv4/ip_forward)"
        printf 'S_RP_ALL=%s\n'  "$(pget net/ipv4/conf/all/rp_filter)"
        printf 'S_RP_WAN=%s\n'  "$(pget "net/ipv4/conf/$WAN/rp_filter")"
        printf 'S_LIBERAL=%s\n' "$(pget net/netfilter/nf_conntrack_tcp_be_liberal)"
    } > "$STATE"
}

restore_state() {
    [[ -f $STATE ]] || return 0
    (
        set +e
        # shellcheck disable=SC1090
        source "$STATE"
        [[ -n ${S_IPFWD:-}   ]] && pset net/ipv4/ip_forward "$S_IPFWD"
        [[ -n ${S_RP_ALL:-}  ]] && pset net/ipv4/conf/all/rp_filter "$S_RP_ALL"
        [[ -n ${S_RP_WAN:-} && -n ${S_WAN:-} ]] && pset "net/ipv4/conf/$S_WAN/rp_filter" "$S_RP_WAN"
        [[ -n ${S_LIBERAL:-} ]] && pset net/netfilter/nf_conntrack_tcp_be_liberal "$S_LIBERAL"
        exit 0
    ) || true
    rm -f "$STATE"
}

rollback() {
    local rc=$?
    trap - EXIT
    if ((TX)); then
        cleanup_rules force
        restore_state
        printf 'Setup failed; cleaned up resources created by this script. Review errors above.\n' >&2
    fi
    exit "$rc"
}

# ---------------------------------------------------------------- apply
apply() {
    validate_config

    for cmd in ip iptables flock awk cut grep modprobe; do
        command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
    done
    command -v tc >/dev/null || warn 'tc (iproute2-tc) not found; fq_codel qdisc will be skipped.'

    if tun_is_ours; then
        printf 'Tunnel %s is already active; nothing to do.\n' "$TUN"
        return 0
    fi
    [[ ! -e /sys/class/net/$TUN ]] || die "$TUN exists and is not owned by this script."

    local pair table chain
    for pair in 'nat VGS_DNAT' 'nat VGS_SNAT' 'mangle VGS_DROP' 'mangle VGS_MSS_IN' \
                'mangle VGS_MSS_OUT' 'filter VGS_FWD' 'filter VGS_INPUT'; do
        read -r table chain <<< "$pair"
        ipt -t "$table" -S >/dev/null
        if ipt -t "$table" -S "$chain" >/dev/null 2>&1; then
            die "Existing chain $chain found; run '$0 --uninstall' first."
        fi
    done

    if [[ $LOCATION == 1 ]]; then
        LOCAL=$IP_IRAN;    PEER=$IP_FOREIGN; INNER=10.200.200.2; OTHER=10.200.200.1
    else
        LOCAL=$IP_FOREIGN; PEER=$IP_IRAN;    INNER=10.200.200.1; OTHER=10.200.200.2
    fi

    # Capture into a variable (grep -q in a pipe + pipefail can give false negatives)
    local local_ips
    local_ips=$(ip -4 -o addr show | awk '{split($4,a,"/"); print a[1]}')
    grep -Fxq "$LOCAL" <<< "$local_ips" || die "Tunnel IP ($LOCAL) is not assigned locally."
    if [[ $LOCATION == 1 ]]; then
        grep -Fxq "$CLIENT" <<< "$local_ips" || die "Client IP ($CLIENT) is not assigned locally."
    fi

    local route
    route=$(ip -4 route get "$PEER" from "$LOCAL")
    WAN=$(awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}' <<< "$route")
    [[ -n $WAN && $WAN != "$TUN" ]] || die 'Cannot determine the public interface.'
    [[ -z $(ip -4 route show exact 10.200.200.0/30) ]] || die 'Tunnel subnet 10.200.200.0/30 is already routed.'

    trap rollback EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    TX=1

    # 1. Kernel modules (conntrack MUST be loaded before touching nf_conntrack sysctls)
    local m
    for m in ip_gre nf_conntrack xt_conntrack xt_tcpmss xt_TCPMSS xt_multiport xt_addrtype \
             xt_comment iptable_filter iptable_mangle iptable_nat; do
        modprobe -q "$m" 2>/dev/null || true
    done

    # 2. Save original sysctls, then apply (no global TCP/congestion changes)
    save_state
    if [[ $LOCATION == 1 ]]; then
        pset net/ipv4/ip_forward 1 || warn 'Could not enable ip_forward.'
    fi
    # Loose reverse-path filtering (2) instead of fully disabling it; only raise if currently strict
    if [[ $(pget net/ipv4/conf/all/rp_filter) == 1 ]]; then pset net/ipv4/conf/all/rp_filter 2 || true; fi
    if [[ $(pget "net/ipv4/conf/$WAN/rp_filter") == 1 ]]; then pset "net/ipv4/conf/$WAN/rp_filter" 2 || true; fi
    if [[ -e /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal ]]; then
        pset net/netfilter/nf_conntrack_tcp_be_liberal 1 || true
    else
        warn 'nf_conntrack_tcp_be_liberal not available (conntrack not loaded?).'
    fi

    # 3. Chains
    ipt -t nat    -N VGS_DNAT
    ipt -t nat    -N VGS_SNAT
    ipt -t mangle -N VGS_DROP
    ipt -t mangle -N VGS_MSS_IN
    ipt -t mangle -N VGS_MSS_OUT
    ipt -t filter -N VGS_FWD
    ipt -t filter -N VGS_INPUT

    # 4. GRE interface (GSO/GRO/TSO left at kernel defaults = low CPU)
    ip link add name "$TUN" type gre local "$LOCAL" remote "$PEER" ttl 255
    ip link set dev "$TUN" alias "$OWNER"
    ip addr add "$INNER/30" dev "$TUN"
    ip link set dev "$TUN" mtu "$MTU" txqueuelen "$TXQ"
    pset "net/ipv4/conf/$TUN/rp_filter" 2 || true
    if command -v tc >/dev/null; then
        tc qdisc replace dev "$TUN" root fq_codel 2>/dev/null || true
    fi
    ip link set dev "$TUN" up

    # 5. mangle: INVALID drop scoped to tunnel/forwarded traffic + conditional MSS clamp
    ipt -t mangle -A VGS_DROP -i "$TUN" -m conntrack --ctstate INVALID -j DROP
    if [[ $LOCATION == 1 ]]; then
        if [[ $BIND_MODE == 2 ]]; then
            ipt -t mangle -A VGS_DROP -i "$WAN" -d "$CLIENT" -p tcp -m multiport --dports "$TUNNEL_PORTS" \
                -m conntrack --ctstate INVALID -j DROP
        else
            ipt -t mangle -A VGS_DROP -i "$WAN" -m addrtype --dst-type LOCAL -p tcp -m multiport --dports "$TUNNEL_PORTS" \
                -m conntrack --ctstate INVALID -j DROP
        fi
    fi
    # Only lower MSS when it is larger than what the tunnel can carry
    ipt -t mangle -A VGS_MSS_IN  -i "$TUN" -p tcp --tcp-flags SYN,RST SYN \
        -m tcpmss --mss "$((MSS + 1)):65535" -j TCPMSS --set-mss "$MSS"
    ipt -t mangle -A VGS_MSS_OUT -o "$TUN" -p tcp --tcp-flags SYN,RST SYN \
        -m tcpmss --mss "$((MSS + 1)):65535" -j TCPMSS --set-mss "$MSS"

    # 6. filter: INPUT (both sides) - accept GRE only from peer, drop other GRE to this IP
    ipt -t filter -A VGS_INPUT -p gre -s "$PEER" -d "$LOCAL" -j ACCEPT
    ipt -t filter -A VGS_INPUT -p gre -d "$LOCAL" -j DROP
    if [[ $LOCATION == 2 ]]; then
        ipt -t filter -A VGS_INPUT -i "$TUN" -j ACCEPT
    else
        ipt -t filter -A VGS_INPUT -i "$TUN" -p icmp -j ACCEPT
        ipt -t filter -A VGS_INPUT -i "$TUN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    fi

    # 7. IRAN node: NAT + FORWARD
    if [[ $LOCATION == 1 ]]; then
        local proto p
        ipt -t nat -A VGS_DNAT -s "$PEER" -j RETURN
        for proto in "${PROTOS[@]}"; do
            for p in "${ADMIN[@]}"; do
                ipt -t nat -A VGS_DNAT -p "$proto" --dport "$p" -j RETURN
            done
        done
        for proto in "${PROTOS[@]}"; do
            if [[ $BIND_MODE == 2 ]]; then
                ipt -t nat -A VGS_DNAT -i "$WAN" -d "$CLIENT" -p "$proto" -m multiport --dports "$TUNNEL_PORTS" \
                    -j DNAT --to-destination "$OTHER"
            else
                ipt -t nat -A VGS_DNAT -i "$WAN" -m addrtype --dst-type LOCAL -p "$proto" -m multiport --dports "$TUNNEL_PORTS" \
                    -j DNAT --to-destination "$OTHER"
            fi
            ipt -t nat -A VGS_SNAT -o "$TUN" -d "$OTHER" -p "$proto" -m conntrack --ctstate DNAT \
                -j SNAT --to-source "$INNER"
            ipt -t filter -A VGS_FWD -i "$WAN" -o "$TUN" -d "$OTHER" -p "$proto" -j ACCEPT
        done
        ipt -t filter -A VGS_FWD -i "$TUN" -o "$WAN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    fi

    # 8. Activate: hook chains in (only after everything is built)
    ipt -t mangle -A PREROUTING  -m comment --comment "$OWNER" -j VGS_DROP
    ipt -t mangle -A PREROUTING  -m comment --comment "$OWNER" -j VGS_MSS_IN
    ipt -t mangle -A POSTROUTING -m comment --comment "$OWNER" -j VGS_MSS_OUT
    ipt -t filter -I INPUT       -m comment --comment "$OWNER" -j VGS_INPUT
    if [[ $LOCATION == 1 ]]; then
        ipt -t filter -I FORWARD     -m comment --comment "$OWNER" -j VGS_FWD
        ipt -t nat    -I PREROUTING  -m comment --comment "$OWNER" -j VGS_DNAT
        ipt -t nat    -A POSTROUTING -m comment --comment "$OWNER" -j VGS_SNAT
    fi

    TX=0
    printf '\n============================================================\n'
    printf 'SUCCESS: %s -> %s | MTU %s | MSS %s | protocols: %s\n' "$INNER" "$OTHER" "$MTU" "$MSS" "${PROTOS[*]}"
    printf 'Test connectivity: ping -c 3 %s\n' "$OTHER"
    if [[ $LOCATION == 1 ]]; then
        printf 'Forwarded ports       : %s\n' "$TUNNEL_PORTS"
        printf 'Protected admin ports : %s\n' "$MANAGEMENT"
    fi
    printf '============================================================\n'
}

# ---------------------------------------------------------------- config / boot
load_config() {
    [[ -f $CONF ]] || die "No saved config at $CONF; run setup first."
    # shellcheck disable=SC1090
    source "$CONF"
}

write_config() {
    mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
    (
        umask 077
        cat > "$CONF" <<EOF
LOCATION=$LOCATION
IP_IRAN=$IP_IRAN
IP_FOREIGN=$IP_FOREIGN
CLIENT=$CLIENT
BIND_MODE=$BIND_MODE
TUNNEL_PORTS=$TUNNEL_PORTS
MANAGEMENT=$MANAGEMENT
UDP_TOO=$UDP_TOO
EOF
    )
}

install_boot() {
    command -v systemctl >/dev/null || { warn 'systemctl not found; skipping boot persistence.'; return 0; }
    [[ -f $0 ]] || { warn 'Script was not run from a file; skipping boot persistence.'; return 0; }
    local src
    src=$(readlink -f "$0")
    if ! [[ $src -ef $SELF_INSTALL ]]; then install -m 700 "$src" "$SELF_INSTALL"; fi
    cat > "$UNIT" <<EOF
[Unit]
Description=GRE relay tunnel (gre-simple)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SELF_INSTALL --apply
ExecStop=$SELF_INSTALL --stop

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable gre-simple.service >/dev/null 2>&1 || warn 'Could not enable gre-simple.service.'
    printf 'Boot persistence enabled (systemd: gre-simple.service).\n'
}

remove_boot() {
    if command -v systemctl >/dev/null && [[ -f $UNIT ]]; then
        systemctl disable gre-simple.service >/dev/null 2>&1 || true
    fi
    rm -f "$UNIT" "$SELF_INSTALL"
    command -v systemctl >/dev/null && systemctl daemon-reload 2>/dev/null || true
}

# ---------------------------------------------------------------- main
((EUID==0)) || die 'Run as root.'

MODE=setup
case "${1:-}" in
    ""|setup)            MODE=setup ;;
    --apply)             MODE=apply ;;
    --stop)              MODE=stop ;;
    --uninstall|remove)  MODE=uninstall ;;
    *) die "Unknown option: $1 (use --apply, --stop or --uninstall)" ;;
esac

command -v iptables >/dev/null || die 'Missing required command: iptables'
command -v ip >/dev/null || die 'Missing required command: ip'
command -v flock >/dev/null || die 'Missing required command: flock'

exec 9>"$LOCK"
flock -n 9 || die 'Another setup is running.'

case $MODE in
    uninstall)
        cleanup_rules
        restore_state
        remove_boot
        rm -rf "$CONF_DIR"
        printf 'Tunnel %s, firewall rules, sysctl changes and boot service removed.\n' "$TUN"
        exit 0
        ;;
    stop)
        cleanup_rules
        restore_state
        printf 'Tunnel %s stopped (config kept in %s).\n' "$TUN" "$CONF"
        exit 0
        ;;
    apply)
        load_config
        apply
        exit 0
        ;;
esac

# ---- interactive setup
[[ ! -e /sys/class/net/$TUN ]] || die "$TUN already exists; run '$0 --uninstall' first."

printf '\n=== GRE Relay v2 | MTU %s / MSS %s ===\n' "$MTU" "$MSS"
read -r -p '1 = IRAN, 2 = FOREIGN: ' LOCATION </dev/tty
[[ $LOCATION == 1 || $LOCATION == 2 ]] || die 'Choose 1 or 2.'

read -r -p 'IRAN tunnel IP (5.202.4.57): ' IP_IRAN </dev/tty
read -r -p 'FOREIGN tunnel IP (91.107.161.207): ' IP_FOREIGN </dev/tty
IP_IRAN=${IP_IRAN:-5.202.4.57}
IP_FOREIGN=${IP_FOREIGN:-91.107.161.207}

if [[ $LOCATION == 1 ]]; then
    read -r -p 'IP users connect to (5.159.54.221): ' CLIENT </dev/tty
    CLIENT=${CLIENT:-5.159.54.221}

    read -r -p 'Forward ports on ONLY client IP or BOTH local IPs? (2 = Only Client IP [Recommended], 1 = Both IPs) [2]: ' BIND_MODE </dev/tty
    BIND_MODE=${BIND_MODE:-2}

    read -r -p 'Ports/Ranges to tunnel (e.g. 9090,7070,2096 or 20000:20100): ' TUNNEL_PORTS </dev/tty
    TUNNEL_PORTS=${TUNNEL_PORTS:-9090,7070,2096}
    TUNNEL_PORTS=${TUNNEL_PORTS// /}

    read -r -p 'Also forward UDP on the same ports? [y/N]: ' UDP_TOO </dev/tty
    if [[ ${UDP_TOO:-n} =~ ^[Yy] ]]; then UDP_TOO=y; else UDP_TOO=n; fi

    read -r -p 'Protected SSH/admin ports, comma-separated [22]: ' MANAGEMENT </dev/tty
    MANAGEMENT=${MANAGEMENT:-22}
    MANAGEMENT=${MANAGEMENT// /}
fi

validate_config
apply
write_config

read -r -p 'Enable automatically at boot (systemd)? [Y/n]: ' BOOT </dev/tty
BOOT=${BOOT:-y}
if [[ $BOOT =~ ^[Yy] ]]; then install_boot; fi

printf 'Uninstall later: sudo bash %s --uninstall\n' "$([[ -f $SELF_INSTALL ]] && echo "$SELF_INSTALL" || echo "$0")"
