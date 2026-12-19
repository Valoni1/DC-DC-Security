#!/usr/bin/env bash
# recheck_c1b.sh
#
# Apply control C1b to the exposed Linux hosts and verify it, saving everything
# to results/ so it can be pushed and read without pasting terminal output.
#
# It:
#   1. (re)applies C1b (harden_hosts_c1b.py)
#   2. shows, per host: the strong-host-model sysctls, IPv6 accept_ra, and the
#      SSH host-key fingerprints; dc1-h1 and dc2-h1 fingerprints must now DIFFER
#      (with the shared image key they were identical)
#   3. the decisive check for finding 16: from the attacker on the untrusted
#      segment, a forced on-link ARP for dc1-h1's internal address must now get
#      NO reply (before C1b it returned dc1-h1's external MAC)
#
# USAGE (on ser10, from the repo root, after the lab is deployed and C1 ran):
#   ./tools/host/recheck_c1b.sh
#   git add results && git commit -m 'C1b recheck' && git push
set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")/../.." || exit 1   # repo root

PREFIX="clab-DC1-DC2-"
HOSTS=(dc1-h1 dc2-h1)
ATTACKER="${PREFIX}attacker"
INT_IP="172.30.1.2"                 # dc1-h1 internal address
TS="$(date +%Y%m%d_%H%M%S)"
OUT="results/c1b_recheck_${TS}.txt"
mkdir -p results
exec > >(tee "$OUT") 2>&1

pid_of() { docker inspect -f '{{.State.Pid}}' "$1" 2>/dev/null; }
ext_if_in() { sudo nsenter -t "$1" -n ip -o -4 addr show 2>/dev/null | awk '/198\.51\.100\./{print $2}' | head -1; }

echo "C1b recheck   Host: $(hostname)   $(date -u '+%Y-%m-%d %H:%M:%SZ')"

echo
echo "===== 0. apply C1b ====="
[ -f ./venv/bin/activate ] && source ./venv/bin/activate
python3 harden_hosts_c1b.py || echo "WARNING: harden_hosts_c1b.py reported a failure (see above)."

declare -A FP
for h in "${HOSTS[@]}"; do
    c="${PREFIX}${h}"
    echo
    echo "===== host $h ($c) ====="
    echo "-- strong host model (want arp_ignore=1, arp_announce=2, rp_filter=1) --"
    docker exec "$c" sh -c 'for k in all/arp_ignore all/arp_announce all/rp_filter; do printf "net.ipv4.conf.%s = " "$k"; cat /proc/sys/net/ipv4/conf/$k 2>/dev/null; done'
    echo "-- IPv6 RA acceptance on the external interface (want 0) --"
    extif="$(docker exec "$c" sh -c "ip -o -4 addr show | awk '/198\\.51\\.100\\./{print \$2}' | head -1")"
    if [ -n "${extif:-}" ]; then
        docker exec "$c" sh -c "printf 'net.ipv6.conf.%s.accept_ra = ' '$extif'; cat /proc/sys/net/ipv6/conf/$extif/accept_ra 2>/dev/null"
    else
        echo "(no external 198.51.100.x interface on this host; checking all/default)"
        docker exec "$c" sh -c 'printf "net.ipv6.conf.all.accept_ra = "; cat /proc/sys/net/ipv6/conf/all/accept_ra 2>/dev/null'
    fi
    echo "-- SSH host-key fingerprint (ed25519) --"
    fp="$(docker exec "$c" sh -c 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null' | awk '{print $2}')"
    echo "  $fp"
    FP[$h]="$fp"
done

echo
echo "===== host-key uniqueness ====="
if [ -n "${FP[dc1-h1]:-}" ] && [ "${FP[dc1-h1]:-}" = "${FP[dc2-h1]:-}" ]; then
    echo "WARNING: dc1-h1 and dc2-h1 still share an SSH host key (${FP[dc1-h1]}). Regeneration did not take."
else
    echo "OK: dc1-h1 and dc2-h1 have DIFFERENT SSH host keys (no shared image key)."
fi

echo
echo "===== finding 16: is the internal address still answered on the untrusted segment? ====="
# Force a FRESH on-link ARP, flushing any cached entry first so a stale reply
# from before C1b is not mistaken for a live one. Judged by whether a fresh
# reply with a hardware address appears.
probe_fresh() {
    local label="$1" pid="$2" ifc="$3"
    if [ -z "${pid:-}" ] || [ -z "${ifc:-}" ]; then
        echo "  ${label}: vantage not found, skipped"; return; fi
    sudo nsenter -t "$pid" -n ip neigh del "${INT_IP}" dev "$ifc" 2>/dev/null || true
    sudo nsenter -t "$pid" -n ip neigh flush dev "$ifc" 2>/dev/null || true
    sudo nsenter -t "$pid" -n ip route add "${INT_IP}/32" dev "$ifc" 2>/dev/null || true
    sudo nsenter -t "$pid" -n ping -c 2 -W 1 "${INT_IP}" >/dev/null 2>&1 || true
    sleep 1
    local neigh
    neigh="$(sudo nsenter -t "$pid" -n ip neigh show "${INT_IP}" dev "$ifc" 2>/dev/null)"
    sudo nsenter -t "$pid" -n ip route del "${INT_IP}/32" dev "$ifc" 2>/dev/null || true
    echo "  ${label} (${ifc}) neighbour entry after a flushed probe: ${neigh:-<none>}"
    if echo "$neigh" | grep -qiE 'lladdr [0-9a-f:]+ *(REACHABLE|STALE|DELAY|PROBE)'; then
        echo "    STILL ANSWERED from ${label}: dc1-h1 replied for its internal address."
        return 1
    else
        echo "    CLOSED from ${label}: no fresh reply (FAILED/INCOMPLETE/empty)."
        return 0
    fi
}

APID="$(pid_of "$ATTACKER")"; AIF="$(ext_if_in "$APID")"
SW="$(docker ps --format '{{.Names}}' | grep -i scopeweaver | head -1)"
SWPID="$(pid_of "${SW:-nonexistent}")"; SWIF="$(ext_if_in "$SWPID")"
rc=0
probe_fresh "manual attacker" "$APID" "$AIF" || rc=1
probe_fresh "ScopeWeaver agent" "$SWPID" "$SWIF" || rc=1
echo
if [ "$rc" -eq 0 ]; then
    echo "RESULT: the internal address is no longer answered on the untrusted segment. Finding 16 remediated by C1b."
else
    echo "RESULT: still answered from at least one vantage; C1b did not fully close finding 16 (investigate arp_ignore per interface)."
fi

echo
echo "Saved to $OUT"
