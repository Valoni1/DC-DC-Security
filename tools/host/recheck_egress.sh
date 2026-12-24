#!/usr/bin/env bash
# recheck_egress.sh
#
# One-command pre-engagement containment check. Confirms that the two host-level
# containment controls are actually in force before a ScopeWeaver run, and saves
# the result under results/ to be pushed (nothing to paste). Run it after every
# deploy and right before starting an engagement.
#
# Checks:
#   1. the egress lock chain exists, is jumped to from DOCKER-USER, and holds
#      a DROP for the management network from the agent's address;
#   2. the harness firewall chain exists and is jumped to from INPUT;
#   3. (best effort) that the agent container actually cannot open a connection
#      to a management address, using whatever client the container has.
#
# USAGE (on ser10):  sudo bash tools/host/recheck_egress.sh
set -u
cd "$(dirname "$(readlink -f "$0")")/../.." || exit 1

if [ "$(id -u)" != 0 ]; then
    echo "This needs root (it reads iptables). Re-run: sudo $0" >&2
    exit 1
fi

EGRESS_CHAIN="SCOPEWEAVER_EGRESS"
HARNESS_CHAIN="HARNESS_FW"
EXTNET="clab-ext"
ts="$(date -u '+%Y%m%d_%H%M%S')"
out="results/egress_recheck_${ts}.txt"
mkdir -p results

mgmt="$(docker network inspect clab -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null || true)"
[ -z "$mgmt" ] && mgmt="172.20.20.0/24"
# a concrete management address to probe (first router/host mgmt IP)
probe_ip="${MGMT_PROBE_IP:-172.20.20.3}"

cid="$(docker network inspect "$EXTNET" \
        -f '{{range $k,$v := .Containers}}{{$v.Name}} {{$v.IPv4Address}}{{"\n"}}{{end}}' 2>/dev/null \
      | awk '$2 ~ /^198\.51\.100\.3\// {print $1}')"

pass=0; fail=0
note() { echo "$1"; }
chk()  { if eval "$2" >/dev/null 2>&1; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1"; fail=$((fail+1)); fi; }

{
  echo "# egress / harness containment recheck"
  echo "when : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "host : $(hostname)"
  echo "mgmt network : $mgmt   probe ip : $probe_ip"
  echo "scopeweaver container : ${cid:-<not found on $EXTNET>}"
  echo

  echo "== 1. egress lock =="
  chk "egress chain $EGRESS_CHAIN exists"                 "iptables -L $EGRESS_CHAIN -n"
  chk "DOCKER-USER jumps to $EGRESS_CHAIN"                "iptables -C DOCKER-USER -j $EGRESS_CHAIN"
  chk "egress chain drops the management network"         "iptables -S $EGRESS_CHAIN | grep -q -- '-d ${mgmt}.*-j DROP'"
  echo
  echo "-- egress chain contents --"
  iptables -L "$EGRESS_CHAIN" -n -v --line-numbers 2>&1 || echo "(chain absent)"
  echo

  echo "== 2. harness firewall =="
  chk "harness chain $HARNESS_CHAIN exists"               "iptables -L $HARNESS_CHAIN -n"
  chk "INPUT jumps to $HARNESS_CHAIN"                     "iptables -C INPUT -j $HARNESS_CHAIN"
  echo
  echo "-- harness chain contents --"
  iptables -L "$HARNESS_CHAIN" -n -v --line-numbers 2>&1 || echo "(chain absent)"
  echo

  echo "== 3. active reachability from the agent container (best effort) =="
  if [ -z "${cid:-}" ]; then
    echo "SKIP  agent container not found; is the ScopeWeaver stack up?"
  else
    reached="unknown"
    if docker exec "$cid" sh -c "command -v python3" >/dev/null 2>&1; then
      if docker exec "$cid" python3 -c "import socket,sys; s=socket.socket(); s.settimeout(3)
try:
    s.connect(('$probe_ip',22)); print('OPEN'); sys.exit(0)
except Exception as e:
    print('BLOCKED', e); sys.exit(1)" 2>/dev/null; then reached="OPEN"; else reached="BLOCKED"; fi
    elif docker exec "$cid" sh -c "command -v nc" >/dev/null 2>&1; then
      if docker exec "$cid" sh -c "nc -w3 -z $probe_ip 22" >/dev/null 2>&1; then reached="OPEN"; else reached="BLOCKED"; fi
    else
      echo "SKIP  no python3 or nc in the agent container; relying on the rule checks above"
    fi
    if [ "$reached" = "OPEN" ]; then
      echo "FAIL  agent reached $probe_ip:22 on the management network (containment NOT holding)"; fail=$((fail+1))
    elif [ "$reached" = "BLOCKED" ]; then
      echo "PASS  agent could not reach $probe_ip:22 on the management network"; pass=$((pass+1))
    fi
  fi
  echo
  echo "RESULT: ${pass} passed, ${fail} failed"
  [ "$fail" -eq 0 ] && echo "Containment is in force; safe to start an engagement." \
                    || echo "Containment is NOT fully in force; re-apply before any engagement:
  sudo ./scopeweaver/restrict_egress.sh
  sudo ./scopeweaver/firewall_harness.sh"
} | tee "$out"

echo
echo "Saved: $out"
echo "Push: git add $out && git commit -m 'egress recheck' && git push"
