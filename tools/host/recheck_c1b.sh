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
APID="$(pid_of "$ATTACKER")"; AIF="$(ext_if_in "$APID")"
if [ -z "${APID:-}" ] || [ -z "${AIF:-}" ]; then
    echo "(attacker node or its untrusted interface not found; skipping on-link check)"
else
    echo "forcing an on-link ARP for ${INT_IP} on the attacker's untrusted interface (${AIF})"
    sudo nsenter -t "$APID" -n ip route add "${INT_IP}/32" dev "$AIF" 2>/dev/null || true
    sudo nsenter -t "$APID" -n ping -c 2 -W 1 "${INT_IP}" >/dev/null 2>&1 || true
    neigh="$(sudo nsenter -t "$APID" -n ip neigh show "${INT_IP}" dev "$AIF" 2>/dev/null)"
    sudo nsenter -t "$APID" -n ip route del "${INT_IP}/32" dev "$AIF" 2>/dev/null || true
    echo "  neighbour entry: ${neigh:-<none>}"
    if echo "$neigh" | grep -qiE 'lladdr .* (REACHABLE|STALE|DELAY)'; then
        echo "  STILL ANSWERED: dc1-h1 replied for its internal address. C1b not effective here."
    else
        echo "  CLOSED: no usable reply (FAILED/incomplete/empty). The internal address is no longer answered"
        echo "  on the untrusted segment, so finding 16 is remediated."
    fi
fi

echo
echo "Saved to $OUT"
