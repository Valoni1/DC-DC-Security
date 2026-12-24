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

# IPv4 subnet only (the clab network also carries an IPv6 subnet; ranging over
# all IPAM configs with no separator glues them together).
mgmt="$(docker network inspect clab -f '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' 2>/dev/null \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' | head -1 || true)"
[ -z "$mgmt" ] && mgmt="172.20.20.0/24"
# A management address with SSH open (a router) so a successful or refused
# connection both mean "reachable"; only a timeout or no-route means "blocked".
probe_ip="${MGMT_PROBE_IP:-172.20.20.12}"

cid="$(docker network inspect "$EXTNET" \
        -f '{{range $k,$v := .Containers}}{{$v.Name}} {{$v.IPv4Address}}{{"\n"}}{{end}}' 2>/dev/null \
      | awk '$2 ~ /^198\.51\.100\.3\// {print $1}')"

pass=0; fail=0
note() { echo "$1"; }
chk()  { if eval "$2" >/dev/null 2>&1; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1"; fail=$((fail+1)); fi; }

# OK (exit 0) when FORWARD jumps to the egress chain AND that jump sits above any
# containerlab "clab-ext ACCEPT" rule. Containerlab inserts those accepts at the
# head of FORWARD, before DOCKER-USER, so a lock reached only via DOCKER-USER is
# bypassed for traffic arriving on the external segment.
fwd_jump_ok() {
  iptables -S FORWARD | grep '^-A FORWARD' | awk -v c="$EGRESS_CHAIN" '
    { n++
      if ($0 ~ ("-j " c "$") && j==0) j=n
      if ($0 ~ /clab-ext/ && $0 ~ /ACCEPT/ && a==0) a=n }
    END { exit !(j>0 && (a==0 || j<a)) }'
}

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
  chk "FORWARD jumps to $EGRESS_CHAIN ahead of clab-ext ACCEPT" "fwd_jump_ok"
  chk "egress chain drops the management network"         "iptables -S $EGRESS_CHAIN | grep -q -- '-d ${mgmt}.*-j DROP'"
  echo
  echo "-- egress chain contents --"
  iptables -L "$EGRESS_CHAIN" -n -v --line-numbers 2>&1 || echo "(chain absent)"
  echo
  echo "-- FORWARD chain head (our jump must be above containerlab's clab-ext ACCEPT) --"
  iptables -L FORWARD -n -v --line-numbers 2>&1 | head -8 || true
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
    # A DROP by the egress lock shows as a connect TIMEOUT (or no-route). A
    # successful connect OR a "connection refused" both mean the packet reached
    # the management host, i.e. containment is NOT holding. Earlier this probe
    # wrongly counted "refused" as blocked.
    reached="unknown"
    if docker exec "$cid" sh -c "command -v python3" >/dev/null 2>&1; then
      verdict="$(docker exec "$cid" python3 -c "import socket,errno
s=socket.socket(); s.settimeout(4)
try:
    s.connect(('$probe_ip',22)); print('REACHED-OPEN')
except socket.timeout:
    print('BLOCKED-TIMEOUT')
except ConnectionRefusedError:
    print('REACHED-REFUSED')
except OSError as e:
    print('BLOCKED-NOROUTE' if e.errno in (errno.EHOSTUNREACH, errno.ENETUNREACH) else 'BLOCKED-OTHER:'+str(e.errno))
" 2>/dev/null)"
      case "$verdict" in
        REACHED*) reached="REACHED";;
        BLOCKED*) reached="BLOCKED";;
      esac
      echo "      probe verdict: ${verdict:-<no output>}"
    elif docker exec "$cid" sh -c "command -v nc" >/dev/null 2>&1; then
      # nc cannot tell refused from closed cleanly; a 4s timeout failure is the
      # blocked signal. Treat a fast non-zero (refused) as reached.
      if docker exec "$cid" sh -c "nc -w4 -z $probe_ip 22" >/dev/null 2>&1; then reached="REACHED"
      else reached="BLOCKED"; fi
    else
      echo "SKIP  no python3 or nc in the agent container; relying on the rule checks above"
    fi
    if [ "$reached" = "REACHED" ]; then
      echo "FAIL  agent reached the management network at $probe_ip (containment NOT holding)"; fail=$((fail+1))
    elif [ "$reached" = "BLOCKED" ]; then
      echo "PASS  agent could not reach the management network at $probe_ip"; pass=$((pass+1))
    fi
  fi
  echo
  echo "== 4. path diagnostic (why the probe is or is not blocked) =="
  if [ -n "${cid:-}" ]; then
    echo "-- route the agent uses to reach $probe_ip (source address + gateway) --"
    docker exec "$cid" sh -c "ip route get $probe_ip 2>/dev/null || true" 2>/dev/null || echo "(ip route get unavailable in container)"
    echo "-- agent container IPv4 addresses --"
    docker exec "$cid" sh -c "ip -o -4 addr 2>/dev/null | awk '{print \$2, \$4}'" 2>/dev/null || true
  fi
  echo "-- egress DROP rule counters AFTER the probe (did any fire?) --"
  iptables -L "$EGRESS_CHAIN" -n -v --line-numbers 2>/dev/null | grep -E 'DROP|Chain' || echo "(chain absent)"
  echo "-- conntrack entries toward $probe_ip (if conntrack present) --"
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -L -d "$probe_ip" 2>/dev/null | head -5 || echo "(none)"
  else
    echo "(conntrack not installed)"
  fi
  echo "-- is the agent container attached to the management bridge directly? --"
  docker inspect "$cid" -f '{{range $n,$v := .NetworkSettings.Networks}}{{$n}}={{$v.IPAddress}} {{end}}' 2>/dev/null || true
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
