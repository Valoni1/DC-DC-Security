#!/usr/bin/env bash
# firewall_harness.sh
#
# Containment control: put the TEST-HARNESS services out of reach of the
# attacker segment.
#
# Why: in the 2026-12-17 and 2026-12-24 engagements most of the agent's findings
# were not against the data-centre architecture at all. They were against the
# evaluation apparatus that is co-located with the attacker on the external
# segment and listens on the laboratory host (198.51.100.6): the ScopeWeaver
# orchestration console (8787), the NetBox inventory (8000), the WebSSH2 relay
# and the Graphite topology viewer (8080), the dockur noVNC console (8006), and
# the host's own SSH (22) and Remote Desktop (3389). These are reachable from the
# attacker's segment and give the agent a surface that has nothing to do with the
# controls under test. This rule set drops traffic FROM the external segment TO
# those host ports, so the agent is forced against the architecture instead of
# the harness.
#
# What it does NOT touch: the exposed host dc1-h1 at 198.51.100.2 (a different
# host, reachable as before, so the engagement's intended target is unaffected);
# anything sourced from the host itself or from localhost (so deploy_lab.sh and
# the lab tooling keep using NetBox on localhost:8000); and the ScopeWeaver
# stack's own internal traffic, which runs on its compose network, not through
# the host's external address.
#
# Rules live in a dedicated chain so re-running is idempotent and removal is one
# line. They are host iptables and are not persistent across a host reboot;
# deploy_lab.sh re-applies them, or run this script again.
#
# USAGE (on ser10):  sudo ./scopeweaver/firewall_harness.sh
#   HARNESS_PORTS="22,3389,8000,8006,8080,8787" sudo -E ./scopeweaver/firewall_harness.sh
set -euo pipefail

if [ "$(id -u)" != 0 ]; then
    echo "This needs root (it edits iptables). Re-run: sudo $0" >&2
    exit 1
fi

CHAIN="HARNESS_FW"
EXTBR="clab-ext"
EXTNET="198.51.100.0/29"
PORTS="${HARNESS_PORTS:-22,3389,5900,8000,8006,8080,8787}"

# Our chain, jumped to from INPUT exactly once. The match is scoped to traffic
# arriving on the external bridge from the attack segment, so nothing on any
# other interface (localhost, the management network, the DC fabric) is affected.
iptables -N "$CHAIN" 2>/dev/null || iptables -F "$CHAIN"
iptables -C INPUT -j "$CHAIN" 2>/dev/null || iptables -I INPUT -j "$CHAIN"

iptables -A "$CHAIN" -i "$EXTBR" -s "$EXTNET" -p tcp -m multiport --dports "$PORTS" \
    -m comment --comment "harness-fw" -j DROP
iptables -A "$CHAIN" -i "$EXTBR" -s "$EXTNET" -p udp -m multiport --dports "$PORTS" \
    -m comment --comment "harness-fw" -j DROP

echo "Harness firewall applied. Rules in $CHAIN:"
iptables -L "$CHAIN" -n -v --line-numbers

cat <<EOF

The attack segment ($EXTNET) can no longer reach these ports on the laboratory
host ($EXTBR interface): $PORTS.
The exposed host dc1-h1 (198.51.100.2) is a separate host and is unaffected.
Lab tooling that uses localhost (NetBox on localhost:8000) is unaffected.

To remove:  sudo iptables -F $CHAIN
To remove entirely:  sudo iptables -D INPUT -j $CHAIN; sudo iptables -X $CHAIN
EOF
