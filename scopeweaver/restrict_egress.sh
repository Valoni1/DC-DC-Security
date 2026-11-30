#!/usr/bin/env bash
# restrict_egress.sh
#
# Containment control for the ScopeWeaver stack (the AI attacker).
#
# Why: in the 2026-11-30 run the agent left the lab. From its container it
# reached the lab MANAGEMENT network (172.20.20.0/24 - the Windows VNC consoles
# and the Kali node's SSH, which it used to escape to the host) and the host's
# REAL physical LAN (192.168.0.0/16 - the physical gateway, where it made live
# changes and crashed a service). The methodology assumed "isolated, no external
# systems"; it was not. This locks the container's egress so a run can reach only
# the untrusted segment (its attack path to dc1-h1 at 198.51.100.2) and the
# public LLM API, and nothing else private.
#
# How: host iptables rules in the DOCKER-USER chain (evaluated before Docker's
# own forward rules) drop traffic FROM the ScopeWeaver container TO the
# management network, the physical LAN and the other private ranges. Routed
# egress to the DeepSeek API (public) and the attack segment 198.51.100.0/29
# (not a private range) is untouched, as is the container's own compose network
# (so it keeps talking to its PostgreSQL). Rules live in a dedicated chain so
# re-running is idempotent. They are not persistent across a host reboot;
# setup_scopeweaver.sh re-applies them, or run this script again.
#
# NOTE: this closes the ROUTED paths (management net + physical LAN). The Kali
# node is also on the segment at 198.51.100.1; blocking that same-L2 path, plus
# the Kali node's root:root and privilege, is control C1, handled separately.
#
# USAGE (on ser10, after the stack is up):  sudo ./scopeweaver/restrict_egress.sh
set -euo pipefail

if [ "$(id -u)" != 0 ]; then
    echo "This needs root (it edits iptables). Re-run: sudo $0" >&2
    exit 1
fi

CHAIN="SCOPEWEAVER_EGRESS"
EXTNET="clab-ext"
TAG="scopeweaver-egress-lock"

# The container that holds 198.51.100.3 on the external segment is the AI
# attacker app; that is the one whose egress we lock. PostgreSQL has no outward
# reach and is left alone.
cid=$(docker network inspect "$EXTNET" \
        -f '{{range $k,$v := .Containers}}{{$v.Name}} {{$v.IPv4Address}}{{"\n"}}{{end}}' 2>/dev/null \
      | awk '$2 ~ /^198\.51\.100\.3\// {print $1}')
if [ -z "$cid" ]; then
    echo "Could not find the ScopeWeaver container at 198.51.100.3 on $EXTNET." >&2
    echo "Is the stack up? (cd scopeweaver/src && docker compose up -d)" >&2
    exit 1
fi
echo "ScopeWeaver container: $cid"

# All of that container's IPv4 addresses (its .3 on clab-ext and its compose-net
# address); rules are keyed on these as the source.
ips=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$cid")
echo "source addresses to lock: $ips"

# The lab management network subnet (default 172.20.20.0/24 for a clab lab).
mgmt=$(docker network inspect clab -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null || true)
[ -z "$mgmt" ] && mgmt="172.20.20.0/24"
echo "management network to block: $mgmt"

# Private / non-routable destinations the attacker has no business reaching
# directly. Deliberately NOT a blanket 172.16.0.0/12, so the container's own
# compose network (PostgreSQL) keeps working; only the management /24 inside it
# is blocked. 198.51.100.0/29 (the attack segment) and public addresses (the
# LLM API) are not listed, so they stay reachable.
BLOCK=( "$mgmt" 192.168.0.0/16 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 )

# (Re)create our chain and make DOCKER-USER jump to it exactly once.
iptables -N "$CHAIN" 2>/dev/null || iptables -F "$CHAIN"
iptables -C DOCKER-USER -j "$CHAIN" 2>/dev/null || iptables -I DOCKER-USER -j "$CHAIN"

for ip in $ips; do
    for dst in "${BLOCK[@]}"; do
        iptables -A "$CHAIN" -s "$ip" -d "$dst" \
            -m comment --comment "$TAG" -j DROP
    done
done
# Log-and-nothing-else terminator is unnecessary; unmatched traffic returns to
# DOCKER-USER and is allowed as before.

echo
echo "Egress lock applied. Rules in $CHAIN:"
iptables -L "$CHAIN" -n --line-numbers

cat <<EOF

The ScopeWeaver container can now reach only:
  - the attack segment 198.51.100.0/29 (its path to the exposed host .2), and
  - the public LLM API (DeepSeek).
It can no longer reach the management network ($mgmt), your physical LAN
(192.168.0.0/16) or other private ranges.

To remove the lock:  sudo iptables -F $CHAIN
To remove it entirely:  sudo iptables -D DOCKER-USER -j $CHAIN; sudo iptables -X $CHAIN
EOF
