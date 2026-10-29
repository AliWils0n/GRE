#!/usr/bin/env bash
# Optimized GRE Relay with Selective Port / Port-Range Forwarding, MSS Fix, BBR & Offload Tuning
# Usage:
#   Setup:     sudo bash gre.sh
#   Uninstall: sudo bash gre.sh --uninstall

set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

TUN=vatan-m2
OWNER=gre-simple-v1
MTU=1420
MSS=1360
TX=0

ipt() { iptables -w 10 "$@"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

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

cleanup_all() {
    set +e
    while ipt -t nat -D PREROUTING -m comment --comment "$OWNER" -j VGS_DNAT 2>/dev/null; do :; done
    while ipt -t nat -D POSTROUTING -m comment --comment "$OWNER" -j VGS_SNAT 2>/dev/null; do :; done
    while ipt -t mangle -D PREROUTING -m comment --comment "$OWNER" -j VGS_MSS 2>/dev/null; do :; done
    while ipt -t mangle -D FORWARD -m comment --comment "$OWNER" -j VGS_MSS 2>/dev/null; do :; done
    while ipt -t mangle -D OUTPUT -m comment --comment "$OWNER" -j VGS_MSS 2>/dev/null; do :; done
    while ipt -t mangle -D POSTROUTING -m comment --comment "$OWNER" -j VGS_MSS 2>/dev/null; do :; done

    ipt -t nat -F VGS_DNAT 2>/dev/null; ipt -t nat -X VGS_DNAT 2>/dev/null
    ipt -t nat -F VGS_SNAT 2>/dev/null; ipt -t nat -X VGS_SNAT 2>/dev/null
    ipt -t mangle -F VGS_MSS 2>/dev/null; ipt -t mangle -X VGS_MSS 2>/dev/null

    if ip link show "$TUN" >/dev/null 2>&1; then
        ip link del dev "$TUN" 2>/dev/null
    fi
}

rollback() {
    local rc=$?
    trap - EXIT
    if ((TX)); then
        cleanup_all
        printf 'Setup failed; attempted cleanup of this script resources. Review errors above.\n' >&2
    fi
    exit "$rc"
}

((EUID==0)) || die 'Run as root.'

if [[ ${1:-} == "--uninstall" || ${1:-} == "remove" ]]; then
    cleanup_all
    printf 'Tunnel %s and all associated firewall rules removed successfully.\n' "$TUN"
    exit 0
fi

for cmd in ip iptables sysctl flock awk cut grep modprobe; do
    command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done

exec 9>/run/gre-simple.lock
flock -n 9 || die 'Another setup is running.'

[[ ! -e /sys/class/net/wilson-gre ]] || die 'Stop/uninstall Wilson GRE first. Do not run both versions together.'
[[ ! -e /etc/systemd/system/wilson-gre.service ]] || die 'Uninstall the Wilson GRE service first so it cannot return at boot.'
[[ ! -e /sys/class/net/$TUN ]] || die "$TUN already exists; run '$0 --uninstall' first."

for pair in 'nat VGS_DNAT' 'nat VGS_SNAT' 'mangle VGS_MSS'; do
    read -r table chain <<< "$pair"
    ipt -t "$table" -S >/dev/null
    if ipt -t "$table" -S "$chain" >/dev/null 2>&1; then
        die "Existing chain $chain found; run '$0 --uninstall' first."
    fi
done

printf '\n=== Optimized GRE | Selective Ports & Ranges | MTU %s / MSS %s ===\n' "$MTU" "$MSS"
read -r -p '1 = IRAN, 2 = FOREIGN: ' LOCATION </dev/tty
[[ $LOCATION == 1 || $LOCATION == 2 ]] || die 'Choose 1 or 2.'

read -r -p 'IRAN tunnel IP (5.202.4.57): ' IP_IRAN </dev/tty
read -r -p 'FOREIGN tunnel IP (91.107.161.207): ' IP_FOREIGN </dev/tty
IP_IRAN=${IP_IRAN:-5.202.4.57}
IP_FOREIGN=${IP_FOREIGN:-91.107.161.207}
ipv4 "$IP_IRAN" && ipv4 "$IP_FOREIGN" && [[ $IP_IRAN != "$IP_FOREIGN" ]] || die 'Invalid endpoint IPs.'

if [[ $LOCATION == 1 ]]; then
    LOCAL=$IP_IRAN; PEER=$IP_FOREIGN; INNER=10.200.200.2; OTHER=10.200.200.1

    read -r -p 'IP users connect to (5.159.54.221): ' CLIENT </dev/tty
    CLIENT=${CLIENT:-5.159.54.221}
    ipv4 "$CLIENT" || die 'Invalid client-facing IP.'

    read -r -p 'Forward ports on BOTH local IPs or ONLY client IP? (1 = Both IPs [Safe], 2 = Only Client IP) [1]: ' BIND_MODE </dev/tty
    BIND_MODE=${BIND_MODE:-1}
    [[ $BIND_MODE == 1 || $BIND_MODE == 2 ]] || die 'Choose 1 or 2.'

    read -r -p 'Ports/Ranges to tunnel (e.g. 8443,19000:19100) [8443,19000:19100]: ' TUNNEL_PORTS </dev/tty
    TUNNEL_PORTS=${TUNNEL_PORTS:-8443,19000:19100}
    TUNNEL_PORTS=${TUNNEL_PORTS// /}
    [[ $TUNNEL_PORTS =~ ^[1-9][0-9]*(:[1-9][0-9]*)?(,[1-9][0-9]*(:[1-9][0-9]*)?)*$ ]] || die 'Invalid port list. Use comma-separated ports or ranges (e.g. 443,8443,19000:19100).'
    IFS=, read -r -a TPORTS <<< "$TUNNEL_PORTS"
    slot_count=0
    for item in "${TPORTS[@]}"; do
        if [[ $item == *:* ]]; then
            p1=${item%:*}
            p2=${item#*:}
            ((p1>=1 && p1<=65535 && p2>=1 && p2<=65535 && p1<p2)) || die "Invalid port range: $item"
            (( !(22>=p1 && 22<=p2) )) || die 'Port range cannot include SSH port 22!'
            slot_count=$((slot_count + 2))
        else
            ((item>=1 && item<=65535)) || die "Invalid tunnel port: $item"
            ((item!=22)) || die 'Cannot tunnel SSH port 22!'
            slot_count=$((slot_count + 1))
        fi
    done
    ((slot_count <= 15)) || die 'Too many ports/ranges for a single multiport rule (max 15 slots; each range uses 2 slots).'

    read -r -p 'Protected SSH/admin ports, comma-separated [22]: ' MANAGEMENT </dev/tty
    MANAGEMENT=${MANAGEMENT:-22}
    MANAGEMENT=${MANAGEMENT// /}
    [[ $MANAGEMENT =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || die 'Invalid management port list.'
    IFS=, read -r -a ADMIN <<< "$MANAGEMENT"
    for p in "${ADMIN[@]}"; do
        [[ ${#p} -le 5 ]] && ((p>=1 && p<=65535)) || die "Invalid admin port: $p"
    done
    [[ ,$MANAGEMENT, == *,22,* ]] || die 'Include port 22 and every custom SSH/admin port.'
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        [[ ,$MANAGEMENT, == *,${SSH_CONNECTION##* },* ]] || die 'Current SSH port is missing from protected ports.'
    fi
else
    LOCAL=$IP_FOREIGN; PEER=$IP_IRAN; INNER=10.200.200.1; OTHER=10.200.200.2
fi

ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$LOCAL" || die "Tunnel IP ($LOCAL) is not assigned locally."
if [[ $LOCATION == 1 ]]; then
    ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$CLIENT" || die "Client IP ($CLIENT) is not assigned locally."
fi

route=$(ip -4 route get "$PEER" from "$LOCAL")
WAN=$(awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}' <<< "$route")
[[ -n $WAN && $WAN != "$TUN" ]] || die 'Cannot determine the public interface.'
[[ -z $(ip -4 route show exact 10.200.200.0/30) ]] || die 'Tunnel subnet 10.200.200.0/30 is already routed.'

trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
TX=1

# 1. Load GRE kernel module & apply sysctl network optimizations
modprobe ip_gre 2>/dev/null || true
sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
sysctl -w net.ipv4.conf."$WAN".rp_filter=0 >/dev/null
sysctl -w net.ipv4.tcp_mtu_probing=1 >/dev/null 2>&1 || true
sysctl -w net.ipv4.tcp_sack=1 >/dev/null 2>&1 || true
sysctl -w net.ipv4.tcp_window_scaling=1 >/dev/null 2>&1 || true
if sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -q bbr; then
    sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true
fi

# 2. Disable NIC packet coalescing (GRO/GSO/TSO) to prevent >MTU oversized packets & SACK storms
if command -v ethtool >/dev/null 2>&1; then
    ethtool -K "$WAN" gro off gso off tso off 2>/dev/null || true
fi

# 3. Create iptables chains
ipt -t nat -N VGS_DNAT
ipt -t nat -N VGS_SNAT
ipt -t mangle -N VGS_MSS

# 4. Create GRE Interface
ip link add name "$TUN" type gre local "$LOCAL" remote "$PEER" ttl 255
ip link set dev "$TUN" alias "$OWNER"
ip addr add "$INNER/30" dev "$TUN"
ip link set dev "$TUN" mtu "$MTU"
ip link set dev "$TUN" up
sysctl -w net.ipv4.conf."$TUN".rp_filter=0 >/dev/null

if command -v ethtool >/dev/null 2>&1; then
    ethtool -K "$TUN" gro off gso off tso off 2>/dev/null || true
fi

# 5. Bidirectional MSS Clamping
ipt -t mangle -A VGS_MSS -i "$TUN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
ipt -t mangle -A VGS_MSS -o "$TUN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"

ipt -t mangle -A PREROUTING -m comment --comment "$OWNER" -j VGS_MSS
ipt -t mangle -A FORWARD -m comment --comment "$OWNER" -j VGS_MSS
ipt -t mangle -A OUTPUT -m comment --comment "$OWNER" -j VGS_MSS
ipt -t mangle -A POSTROUTING -m comment --comment "$OWNER" -j VGS_MSS

# 6. NAT & Port Forwarding Rules (IRAN Node)
if [[ $LOCATION == 1 ]]; then
    for proto in tcp udp; do
        for p in "${ADMIN[@]}"; do
            ipt -t nat -A VGS_DNAT -p "$proto" --dport "$p" -j RETURN
        done

        if [[ $BIND_MODE == 2 ]]; then
            ipt -t nat -A VGS_DNAT -d "$CLIENT" -p "$proto" -m multiport --dports "$TUNNEL_PORTS" -j DNAT --to-destination "$OTHER"
        else
            ipt -t nat -A VGS_DNAT -d "$CLIENT" -p "$proto" -m multiport --dports "$TUNNEL_PORTS" -j DNAT --to-destination "$OTHER"
            ipt -t nat -A VGS_DNAT -i "$WAN" -m addrtype --dst-type LOCAL -p "$proto" -m multiport --dports "$TUNNEL_PORTS" -j DNAT --to-destination "$OTHER"
        fi
    done

    ipt -t nat -A VGS_SNAT -o "$TUN" -d "$OTHER" -m conntrack --ctstate DNAT -j SNAT --to-source "$INNER"
    ipt -t nat -A PREROUTING -m comment --comment "$OWNER" -j VGS_DNAT
    ipt -t nat -A POSTROUTING -m comment --comment "$OWNER" -j VGS_SNAT
fi

TX=0
printf '\n============================================================\n'
printf 'SUCCESS: Configured %s -> %s (MTU %s, MSS %s)\n' "$INNER" "$OTHER" "$MTU" "$MSS"
printf 'Test connectivity: ping -c 3 %s\n' "$OTHER"
if [[ $LOCATION == 1 ]]; then
    printf 'Forwarded TCP/UDP Ports : %s\n' "$TUNNEL_PORTS"
    printf 'Protected Admin Ports   : %s\n' "$MANAGEMENT"
fi
printf 'To remove tunnel later  : sudo bash %s --uninstall\n' "$0"
printf '============================================================\n'
