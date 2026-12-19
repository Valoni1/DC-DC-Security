#!/usr/bin/env bash
# check_l2_adjacency.sh
#
# Read-only diagnostic for the "internal address reachable at Layer 2 on the
# untrusted segment" finding (Finding 16 of the second ScopeWeaver report).
#
# It answers one question: WHY is dc1-h1's internal address (172.30.1.x) visible
# from the attacker on the untrusted segment (198.51.100.0/29)?
#   (a) the two segments share a broadcast domain (a real Layer 2 merge), or
#   (b) dc1-h1 is dual-homed and answers for its internal IP on its external
#       interface because of the Linux weak host model / ARP flux (arp_ignore=0),
#       and/or forwards between its interfaces (ip_forward=1).
# These have different fixes, so the finding must be classified before it is
# asserted as an architecture result.
#
# Makes NO changes: it only reads interface, bridge, sysctl and neighbour state
# and sends ARP/ping probes. Run on the ser10 host from the repo root.
#
# Usage:  sudo bash tools/host/check_l2_adjacency.sh
# Output is printed and saved to results/l2_adjacency_check_<timestamp>.txt

set -u
LAB="DC1-DC2"
ATT="clab-${LAB}-attacker"
HOST="clab-${LAB}-dc1-h1"
LEAF="clab-${LAB}-dc1-l1"
EXT_NET="198.51.100.0/29"

ts="$(date +%Y%m%d_%H%M%S)"
mkdir -p results
OUT="results/l2_adjacency_check_${ts}.txt"

# Print to screen and file.
exec > >(tee "$OUT") 2>&1

line() { printf '\n==== %s ====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

dex() {  # docker exec into a container, tolerate missing tools
    local c="$1"; shift
    docker exec "$c" sh -c "$*" 2>&1
}

echo "Layer 2 adjacency diagnostic"
echo "Host: $(hostname)   Date: $(date -u '+%Y-%m-%d %H:%M:%SZ')"
echo "Lab: $LAB   attacker=$ATT   dc1-h1=$HOST   dc1-l1=$LEAF"

# -------------------------------------------------------------------------
line "0. Containers present"
docker ps --format '{{.Names}}\t{{.Image}}' | grep -E "clab-${LAB}-|scopeweaver" | sort

# -------------------------------------------------------------------------
line "1. Host bridges and their members"
echo "# Every Linux bridge on the host and the interfaces enslaved to it."
echo "# clab-ext should be its OWN bridge; the dc1-h1<->dc1-l1 link is a"
echo "# point-to-point veth and should NOT be on clab-ext."
for br in $(ls /sys/class/net 2>/dev/null); do
    if [ -d "/sys/class/net/$br/bridge" ]; then
        echo "bridge: $br"
        for ifc in $(ls "/sys/class/net/$br/brif" 2>/dev/null); do
            echo "    member: $ifc"
        done
    fi
done
echo
echo "# Bridge named clab-ext (the untrusted segment):"
ip -d link show type bridge 2>/dev/null | grep -A2 -i "clab-ext" || echo "(no bridge literally named clab-ext; it may be a docker network - see below)"
echo
echo "# Docker networks (clab-ext is created as a docker network by deploy_lab.sh):"
docker network ls | grep -Ei "clab|ext|bridge" || true
echo
echo "# clab-ext docker network detail (subnet + bridge name + attached containers):"
EXTNET="$(docker network ls --format '{{.Name}}' | grep -i 'clab-ext' | head -1)"
if [ -n "${EXTNET:-}" ]; then
    docker network inspect "$EXTNET" --format 'driver={{.Driver}} bridge={{index .Options "com.docker.network.bridge.name"}}' 2>/dev/null
    docker network inspect "$EXTNET" --format '{{range .IPAM.Config}}subnet={{.Subnet}} gw={{.Gateway}}{{end}}' 2>/dev/null
    echo "attached:"; docker network inspect "$EXTNET" --format '{{range $k,$v := .Containers}}  {{$v.Name}} {{$v.IPv4Address}} {{$v.MacAddress}}{{"\n"}}{{end}}' 2>/dev/null
else
    echo "(could not find a docker network matching clab-ext)"
fi

# -------------------------------------------------------------------------
line "1b. Deployment-state check (is the data plane actually up?)"
echo "# The hosts always have eth0 on the clab management network (172.20.20.0/24)."
echo "# The topology links (dc1-h1 external 198.51.100.2 and internal 172.30.x,"
echo "# attacker 198.51.100.1) only exist when the lab is fully deployed. A"
echo "# container restart or a host reboot drops those veth links."
H_EXT="$(dex "$HOST" "ip -o -4 addr show | grep -c '198\\.51\\.100\\.'")"
H_INT="$(dex "$HOST" "ip -o -4 addr show | grep -c '172\\.30\\.'")"
A_EXT="$(dex "$ATT" "ip -o -4 addr show | grep -c '198\\.51\\.100\\.'")"
echo "dc1-h1 has external 198.51.100.x: $([ "${H_EXT:-0}" -gt 0 ] && echo yes || echo NO)"
echo "dc1-h1 has internal 172.30.x:     $([ "${H_INT:-0}" -gt 0 ] && echo yes || echo NO)"
echo "attacker has external 198.51.100.x: $([ "${A_EXT:-0}" -gt 0 ] && echo yes || echo NO)"
if [ "${H_EXT:-0}" -eq 0 ] || [ "${H_INT:-0}" -eq 0 ] || [ "${A_EXT:-0}" -eq 0 ]; then
    echo
    echo "*** LAB DATA PLANE IS NOT FULLY UP ***"
    echo "The hosts/attacker are missing their topology interfaces, so the Layer 2"
    echo "test cannot be evaluated in this state. Redeploy the lab, then re-run:"
    echo "    sudo bash deploy_lab.sh        # or: sudo clab deploy -t DC1-DC2.clab.yaml --reconfigure"
    echo "The sections below are reported for completeness but will be incomplete."
fi

# -------------------------------------------------------------------------
line "2. dc1-h1 interfaces, addresses and host-model / forwarding settings"
echo "# Is dc1-h1 dual-homed, and does it use the weak host model / forward?"
echo "-- addresses --"; dex "$HOST" "ip -br addr"
echo "-- routes --";    dex "$HOST" "ip route"
echo "-- link MACs --"; dex "$HOST" "ip -br link"
echo "-- forwarding + ARP host-model sysctls (0=weak host model, answers ARP for any local IP on any iface) --"
dex "$HOST" "for k in net.ipv4.ip_forward net.ipv4.conf.all.arp_ignore net.ipv4.conf.all.arp_announce net.ipv4.conf.all.rp_filter net.ipv4.conf.eth2.arp_ignore net.ipv4.conf.eth2.rp_filter net.ipv4.conf.eth1.arp_ignore; do printf '%s = ' \"\$k\"; cat /proc/sys/\$(echo \$k | tr . /) 2>/dev/null || echo '?'; done"
echo
echo "-- which interfaces hold the internal (172.30.x) and external (198.51.100.x) addresses --"
dex "$HOST" "ip -o addr show | grep -E '172\\.30\\.|198\\.51\\.100\\.'"
# Find interfaces by the address they carry, not by assuming eth1/eth2 names.
DC1H1_INT_IP="$(dex "$HOST" "ip -o -4 addr show | awk '/172\\.30\\./{print \$4}' | cut -d/ -f1 | head -1")"
EXT_IF="$(dex "$HOST" "ip -o -4 addr show | awk '/198\\.51\\.100\\./{print \$2}' | head -1")"
INT_IF="$(dex "$HOST" "ip -o -4 addr show | awk '/172\\.30\\./{print \$2}' | head -1")"
ETH2_MAC="$(dex "$HOST" "cat /sys/class/net/${EXT_IF:-nonexistent}/address 2>/dev/null")"
ETH1_MAC="$(dex "$HOST" "cat /sys/class/net/${INT_IF:-nonexistent}/address 2>/dev/null")"
echo "dc1-h1 internal IP = ${DC1H1_INT_IP:-unknown}   external-iface=${EXT_IF:-none} MAC=${ETH2_MAC:-?}   internal-iface=${INT_IF:-none} MAC=${ETH1_MAC:-?}"

# -------------------------------------------------------------------------
# The real AI agent (ScopeWeaver) sits on clab-ext ONLY. The clab "attacker"
# node also has a management interface (172.20.20.0/24), so its natural route to
# the internal IP can go over management and mask what is reachable on the
# UNTRUSTED segment. So we (a) show the agent's own vantage, and (b) force an
# on-link ARP test on the untrusted interface, bypassing routing, via nsenter
# into the node's network namespace (uses the host's ip/ping binaries).
INT="${DC1H1_INT_IP:-172.30.1.2}"
pid_of() { docker inspect -f '{{.State.Pid}}' "$1" 2>/dev/null; }
ext_if_in() { nsenter -t "$1" -n ip -o -4 addr show 2>/dev/null | awk '/198\.51\.100\./{print $2}' | head -1; }

# Forced on-link ARP test: temporarily route <ip>/32 out the clab-ext interface
# in the node's netns, ping it, read the neighbour entry, then remove the route.
# Self-reverting; touches only an ephemeral /32 in a throwaway vantage node.
probe_onlink() {
    local pid="$1" ifc="$2" tgt="$3"
    if [ -z "$pid" ] || [ -z "$ifc" ]; then echo "(no pid/interface)"; return; fi
    nsenter -t "$pid" -n ip route add "${tgt}/32" dev "$ifc" 2>/dev/null
    nsenter -t "$pid" -n ping -c 2 -W 1 "$tgt" >/dev/null 2>&1
    echo "neighbour entry for $tgt forced on-link via $ifc:"
    nsenter -t "$pid" -n ip neigh show "$tgt" dev "$ifc" 2>/dev/null | sed 's/^/    /'
    nsenter -t "$pid" -n ip route del "${tgt}/32" dev "$ifc" 2>/dev/null
}

line "3. ScopeWeaver agent vantage (the actual AI attacker, clab-ext only)"
SW="$(docker ps --format '{{.Names}}' | grep -i scopeweaver | head -1)"
SW_PID="$(pid_of "${SW:-nonexistent}")"
echo "agent container: ${SW:-not found}"
if [ -n "${SW_PID:-}" ]; then
    echo "-- agent addresses --";               nsenter -t "$SW_PID" -n ip -br addr 2>/dev/null
    echo "-- agent natural route to ${INT} --"; nsenter -t "$SW_PID" -n ip route get "${INT}" 2>/dev/null
    SW_IF="$(ext_if_in "$SW_PID")"
    echo "-- forced on-link ARP for ${INT} on the agent's untrusted interface (${SW_IF:-?}) --"
    probe_onlink "$SW_PID" "${SW_IF:-}" "${INT}"
else
    echo "(ScopeWeaver container not running; skipping agent vantage)"
fi

line "3b. Manual attacker node (has a management interface; shows routing contamination)"
ATT_PID="$(pid_of "$ATT")"
echo "-- attacker addresses/routes --"; dex "$ATT" "ip -br addr; echo ---; ip route"
echo "-- natural route to ${INT} (may go via management, not the untrusted segment) --"
dex "$ATT" "ip route get ${INT}"
ATT_IF="$(ext_if_in "$ATT_PID")"
echo "-- forced on-link ARP for the EXTERNAL IP 198.51.100.2 on ${ATT_IF:-?} (baseline, should answer) --"
probe_onlink "$ATT_PID" "${ATT_IF:-}" "198.51.100.2"
echo "-- forced on-link ARP for the INTERNAL IP ${INT} on ${ATT_IF:-?} (the actual question) --"
probe_onlink "$ATT_PID" "${ATT_IF:-}" "${INT}"
echo
echo "# Interpretation: if the forced on-link probe of ${INT} returns dc1-h1's"
echo "# EXTERNAL MAC (${ETH2_MAC:-?}), then dc1-h1 answers for its internal IP on"
echo "# the untrusted segment = weak host model. If it returns FAILED/empty, dc1-h1"
echo "# does NOT answer there and the internal IP is not L2-reachable on clab-ext."

# -------------------------------------------------------------------------
line "4. Verdict inputs (read the three facts below together)"
echo "A. Is clab-ext a separate bridge from the dc1-h1<->dc1-l1 link?   (Section 1)"
echo "B. Does the attacker's MAC for the internal IP equal dc1-h1 eth2 MAC (${ETH2_MAC:-?})?   (Section 3)"
echo "C. Is dc1-h1 ip_forward=1 and/or arp_ignore=0?   (Section 2)"
echo
echo "If A = separate AND B = eth2 MAC  -> weak host model on a dual-homed host"
echo "   (dc1-h1 answers for its internal IP on the external interface); NOT a"
echo "   broadcast-domain merge. Fix = host-model hardening (arp_ignore/rp_filter)"
echo "   or removing the exposed host's internal L3 presence, not re-bridging."
echo "If A = same bridge                 -> a genuine Layer 2 merge (emulation or"
echo "   design error); fix = separate the bridges."
echo
echo "Saved to $OUT"
