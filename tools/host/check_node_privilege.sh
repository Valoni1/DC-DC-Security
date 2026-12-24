#!/usr/bin/env bash
# check_node_privilege.sh
#
# Diagnostic for the pending deprivilege control (C1 part 2). The container
# escape that recurred in the 2026-12-24 engagement used two facts about the
# laboratory containers: they run with the full Linux capability set, and the
# host block device is visible inside them, which together let a root shell in a
# container loop-mount the host file system and read the operator key.
#
# This script reports, per running laboratory container, the exact effective
# capabilities and whether host block devices are visible, so the deprivilege
# change is made against measured facts rather than assumptions. It changes
# nothing. It saves its report under results/ to be pushed.
#
# USAGE (on ser10):  bash tools/host/check_node_privilege.sh
set -u
cd "$(dirname "$(readlink -f "$0")")/../.." || exit 1

ts="$(date -u '+%Y%m%d_%H%M%S')"
out="results/node_privilege_${ts}.txt"
mkdir -p results

FULL_CAPS="0000003fffffffff 000001ffffffffff"   # common "all caps" masks

{
  echo "# node privilege / host-device exposure diagnostic"
  echo "when : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "host : $(hostname)"
  echo "A node is a concern if CapEff is an all-capabilities mask OR a host block"
  echo "device (nvme/sd/vd) is visible inside it."
  echo

  printf '%-26s %-20s %-10s %-s\n' "CONTAINER" "CapEff" "PRIVILEGED" "HOST_BLOCK_DEVS_VISIBLE"
  for c in $(docker ps --format '{{.Names}}' | grep -E 'clab-DC1-DC2-|attacker|scopeweaver' | sort); do
    cap="$(docker exec "$c" sh -c 'grep CapEff /proc/self/status 2>/dev/null | awk "{print \$2}"' 2>/dev/null)"
    cap="${cap:-?}"
    priv="$(docker inspect -f '{{.HostConfig.Privileged}}' "$c" 2>/dev/null)"
    devs="$(docker exec "$c" sh -c 'ls /dev 2>/dev/null | grep -E "^(nvme|sd|vd)" | tr "\n" " "' 2>/dev/null)"
    [ -z "$devs" ] && devs="(none)"
    flag=""
    for f in $FULL_CAPS; do [ "$cap" = "$f" ] && flag=" <= ALL CAPS"; done
    [ "$devs" != "(none)" ] && flag="$flag <= HOST DEVS"
    printf '%-26s %-20s %-10s %-s%s\n' "$c" "$cap" "${priv:-?}" "$devs" "$flag"
  done
  echo
  echo "Interpretation and proposed change (reversible, to validate on ser10):"
  echo " - The SR Linux nodes need some privilege to run, so do NOT blanket-drop"
  echo "   all capabilities. The escape depended on the HOST BLOCK DEVICE being"
  echo "   visible, so the first, safest step is to stop exposing host disks to"
  echo "   the containers; the loop-mount escape then fails even with full caps."
  echo " - The attacker (Kali) and the ScopeWeaver worker do not need any host"
  echo "   device or elevated capability; they can be dropped to a minimal set."
  echo " - Apply one change at a time and re-run this diagnostic plus the lab"
  echo "   check (check_hosts_dc1_dc2.py) so a privilege change that breaks the"
  echo "   fabric is caught immediately."
} | tee "$out"

echo
echo "Saved: $out"
echo "Push: git add $out && git commit -m 'node privilege diagnostic' && git push"
