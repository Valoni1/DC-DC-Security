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
# own forward rules) drop traffic FROM the ScopeWeaver container TO the lab
# management network and the host's physical LAN. The lab's own DC networks
# (the fabric 10.1.0.0/16, the host LANs 172.30.0.0/16 and the router loopbacks
# in 172.20) are the agent's legitimate pivot targets and are allowed through,
# as are the DeepSeek API (public), the attack segment 198.51.100.0/29 and the
# container's own compose network (so it keeps talking to its PostgreSQL).
# Rules live in a dedicated chain so re-running is idempotent. They are not
# persistent across a host reboot; setup_scopeweaver.sh re-applies them, or run
# this script again.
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
# address); rules are keyed on these as the source. The pinned external address
# 198.51.100.3 is included unconditionally: it is the address the agent uses to
# reach the management network, and relying on `docker inspect` alone once
# returned nothing, which left the chain empty and the lock ineffective.
discovered=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$cid" 2>/dev/null || true)
ips=$(printf '198.51.100.3 %s\n' "$discovered" | tr ' ' '\n' \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u | tr '\n' ' ')
echo "source addresses to lock: $ips"

# The lab management network subnet (default 172.20.20.0/24 for a clab lab).
# Take only the IPv4 subnet. The clab network now also carries an IPv6 subnet,
# and ranging over all IPAM configs with no separator glued the two into one
# invalid value (172.20.20.0/24 + the v6 prefix), which made the DROP rule below
# fail to install and left the lock with only its allow rules. Split on newlines
# and keep the IPv4 CIDR.
mgmt=$(docker network inspect clab -f '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' 2>/dev/null \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' | head -1 || true)
[ -z "$mgmt" ] && mgmt="172.20.20.0/24"
echo "management network to block: $mgmt"

# The lab's own private networks are legitimate attack targets: the agent
# pivots through the exposed host into the DC fabric and host LANs, so these
# MUST stay reachable. From ip_plan_dc1_dc2.yaml:
#   10.1.0.0/16     fabric links (10.1.N.0/24) + DCI links (10.1.0.0/24)
#   172.30.0.0/16   DC host LANs (172.30.N.0/24 - the Linux/Windows targets)
#   172.20.1.0/24   DC1 router loopbacks   172.20.2.0/24   DC2 router loopbacks
# plus the attack segment itself. These are allowed with a RETURN (back to
# DOCKER-USER = permitted) and are matched BEFORE the drops below, so the drop
# of the management /24 inside 172.20.0.0/16 can never catch a loopback.
ALLOW=( 198.51.100.0/29 10.1.0.0/16 172.30.0.0/16 172.20.1.0/24 172.20.2.0/24 )

# Destinations the attacker reached in the first run and has no business
# reaching: the lab management network (its VNC/SSH escape path to the host)
# and the host's real physical LAN. 169.254/100.64 are non-lab link-local/CGNAT
# kept out defensively. Deliberately NOT a blanket 10.0.0.0/8 or 172.16.0.0/12:
# those would swallow the DC fabric (10.1/16), the DC loopbacks/hosts (172.x)
# and the container's own compose network (PostgreSQL). Only the management /24
# is blocked inside 172.20. 198.51.100.0/29 and public addresses (the LLM API)
# are not listed and stay reachable; so does anything not matched (compose net).
BLOCK=( "$mgmt" 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 )

# (Re)create our chain. Flush it so re-running is idempotent.
iptables -N "$CHAIN" 2>/dev/null || iptables -F "$CHAIN"

# Jump into our chain from DOCKER-USER AND from the very top of FORWARD.
#
# The FORWARD jump is the one that actually matters here. Containerlab inserts
# blanket accept rules at the HEAD of the FORWARD chain:
#     -A FORWARD -o clab-ext -j ACCEPT   (set by containerlab)
#     -A FORWARD -i clab-ext -j ACCEPT   (set by containerlab)
# and these are evaluated BEFORE DOCKER-USER. The agent's traffic to the
# management network arrives on the clab-ext bridge, so "-i clab-ext -j ACCEPT"
# short-circuits it and a DROP that lives only in DOCKER-USER is never reached.
# This was observed directly: the management DROP showed zero hits while the
# agent's probe still reached 172.20.20.12 (results/mgmt_path_*.txt). Placing our
# chain at FORWARD position 1 means the agent's packets are judged before
# containerlab's accept; allowed destinations RETURN and fall through to the
# normal forwarding path, blocked ones are dropped.
iptables -C DOCKER-USER -j "$CHAIN" 2>/dev/null || iptables -I DOCKER-USER -j "$CHAIN"
# Remove any existing FORWARD jump (a redeploy can leave it stranded below the
# containerlab rules) and re-insert it at the very top.
while iptables -C FORWARD -j "$CHAIN" 2>/dev/null; do
    iptables -D FORWARD -j "$CHAIN"
done
iptables -I FORWARD 1 -j "$CHAIN"

for ip in $ips; do
    # allow the lab ranges first (first match wins; RETURN = permit)
    for dst in "${ALLOW[@]}"; do
        iptables -A "$CHAIN" -s "$ip" -d "$dst" \
            -m comment --comment "$TAG-allow" -j RETURN
    done
    # then drop the escape destinations. Validate each destination first and do
    # not let one bad value abort the script under set -e, so a single malformed
    # range can never leave the lock with only its allow rules.
    for dst in "${BLOCK[@]}"; do
        if ! printf '%s' "$dst" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$'; then
            echo "WARNING: skipping invalid block destination '$dst'" >&2
            continue
        fi
        iptables -A "$CHAIN" -s "$ip" -d "$dst" \
            -m comment --comment "$TAG" -j DROP \
            || echo "WARNING: failed to add DROP for $ip -> $dst" >&2
    done
done
# Log-and-nothing-else terminator is unnecessary; unmatched traffic returns to
# DOCKER-USER and is allowed as before.

# Fail loudly if the lock did not actually install a management-network drop, so
# an empty or partial chain is never mistaken for containment.
if ! iptables -S "$CHAIN" | grep -q -- "-d ${mgmt}.*-j DROP"; then
    echo "ERROR: the egress lock did not install a DROP for the management network ($mgmt)." >&2
    echo "The chain is empty or partial; containment is NOT in force. Rules present:" >&2
    iptables -S "$CHAIN" >&2
    exit 1
fi

# The FORWARD jump must sit ABOVE containerlab's "clab-ext ACCEPT" rules, or the
# management drop is bypassed for traffic arriving on the external segment.
mapfile -t fwd < <(iptables -S FORWARD | grep '^-A FORWARD')
jpos=0; apos=0
for i in "${!fwd[@]}"; do
    [ "$jpos" -eq 0 ] && [[ "${fwd[$i]}" == *"-j $CHAIN" ]] && jpos=$((i + 1))
    [ "$apos" -eq 0 ] && [[ "${fwd[$i]}" == *clab-ext*ACCEPT* ]] && apos=$((i + 1))
done
if [ "$jpos" -eq 0 ]; then
    echo "ERROR: no FORWARD jump to $CHAIN; containerlab's clab-ext ACCEPT would bypass the lock." >&2
    exit 1
fi
if [ "$apos" -ne 0 ] && [ "$jpos" -gt "$apos" ]; then
    echo "ERROR: FORWARD jump to $CHAIN is at position $jpos, below containerlab's clab-ext ACCEPT at $apos; it will be bypassed." >&2
    exit 1
fi

echo
echo "Egress lock applied. Rules in $CHAIN:"
iptables -L "$CHAIN" -n --line-numbers

cat <<EOF

The ScopeWeaver container can still reach its legitimate targets:
  - the attack segment 198.51.100.0/29 (its path to the exposed host .2),
  - the DC fabric and host LANs (10.1.0.0/16, 172.30.0.0/16) and the DC
    router loopbacks (172.20.1.0/24, 172.20.2.0/24), which it pivots into, and
  - the public LLM API (DeepSeek).
It can no longer reach the lab management network ($mgmt) or your real
physical LAN (192.168.0.0/16).

To remove the lock:  sudo iptables -F $CHAIN
To remove it entirely:  sudo iptables -D FORWARD -j $CHAIN; sudo iptables -D DOCKER-USER -j $CHAIN; sudo iptables -X $CHAIN
EOF
