#!/usr/bin/env bash
# capture_mgmt_path.sh
#
# One-shot diagnostic: WHY does the ScopeWeaver agent still reach the lab
# management network (172.20.20.0/24) even though the egress lock installs a
# DROP for the agent's source addresses, and those DROP rules show zero hits?
#
# It captures the agent's probe on BOTH host bridges at the same time (the
# management bridge where the traffic arrives, and the external segment where
# the agent lives) so the REAL source address and path are unambiguous, then
# dumps the routing and forwarding state that decides where the packet goes.
# Everything is read-only; nothing is changed. Output is saved to results/.
#
# USAGE (on ser10):  sudo bash tools/host/capture_mgmt_path.sh [probe_ip]
set -uo pipefail

if [ "$(id -u)" != 0 ]; then
    echo "This needs root (tcpdump + iptables). Re-run: sudo bash $0" >&2
    exit 1
fi

PROBE_IP="${1:-172.20.20.12}"
PROBE_PORT=22
EXTNET="clab-ext"
MGMTNET="clab"
TS="$(date -u +%Y%m%d_%H%M%S)"
OUT="results/mgmt_path_${TS}.txt"
mkdir -p results
exec > >(tee "$OUT") 2>&1

echo "# management-reach path capture"
echo "when : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "host : $(hostname)"
echo "probe: ${PROBE_IP}:${PROBE_PORT}"
echo

# -- resolve the ScopeWeaver agent container (the one holding .3 on clab-ext) --
cid=$(docker network inspect "$EXTNET" \
        -f '{{range $k,$v := .Containers}}{{$v.Name}} {{$v.IPv4Address}}{{"\n"}}{{end}}' 2>/dev/null \
      | awk '$2 ~ /^198\.51\.100\.3\// {print $1}')
if [ -z "$cid" ]; then
    echo "could not find the agent container at 198.51.100.3 on $EXTNET; is the stack up?"
    exit 1
fi
echo "agent container : $cid"

# -- resolve the host bridge interface name for a docker network --
brname() {
    local net="$1" name
    name=$(docker network inspect "$net" -f '{{index .Options "com.docker.network.bridge.name"}}' 2>/dev/null)
    if [ -z "$name" ]; then
        local id
        id=$(docker network inspect "$net" -f '{{.Id}}' 2>/dev/null)
        [ -n "$id" ] && name="br-${id:0:12}"
    fi
    echo "$name"
}
MGMT_BR=$(brname "$MGMTNET")
EXT_BR=$(brname "$EXTNET")
echo "mgmt bridge     : ${MGMT_BR:-<unknown>}  (network $MGMTNET)"
echo "ext  bridge     : ${EXT_BR:-<unknown>}  (network $EXTNET)"
echo

echo "== 1. host forwarding / routing context =="
echo "net.ipv4.ip_forward = $(cat /proc/sys/net/ipv4/ip_forward)"
echo "-- host route to ${PROBE_IP} --"
ip route get "$PROBE_IP" 2>&1 || true
echo "-- host addresses on the mgmt bridge --"
[ -n "$MGMT_BR" ] && ip -o -4 addr show "$MGMT_BR" 2>/dev/null || echo "(mgmt bridge not found)"
echo

echo "== 2. is a dual-homed lab node relaying? (nodes on BOTH clab-ext and mgmt) =="
# The manual attacker node is known to sit on clab-ext (198.51.100.1) AND the
# mgmt net. If the agent's packets are relayed through it, the mgmt bridge will
# see that node's address as the source, not the agent's, which is exactly why
# a source-keyed DROP on the agent would never fire.
for c in $(docker ps --format '{{.Names}}'); do
    nets=$(docker inspect -f '{{range $n,$v := .NetworkSettings.Networks}}{{$n}}={{$v.IPAddress}} {{end}}' "$c" 2>/dev/null)
    if echo "$nets" | grep -q "$EXTNET=" && echo "$nets" | grep -q "$MGMTNET="; then
        fwd=$(docker exec "$c" cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "?")
        echo "DUAL-HOMED: $c  [$nets]  ip_forward=$fwd"
    fi
done
echo "(if any node above is on both and forwards, it is a relay path)"
echo

echo "== 3. simultaneous capture of the probe =="
PCAP_MGMT="results/.capmgmt_${TS}.txt"
PCAP_EXT="results/.capext_${TS}.txt"
# -e shows MAC addrs (tells us the previous hop), -n no DNS, -tttt timestamps.
if [ -n "$MGMT_BR" ]; then
    timeout 10 tcpdump -lnee -i "$MGMT_BR" "host $PROBE_IP and tcp port $PROBE_PORT" >"$PCAP_MGMT" 2>/dev/null &
    P1=$!
fi
if [ -n "$EXT_BR" ]; then
    timeout 10 tcpdump -lnee -i "$EXT_BR" "tcp port $PROBE_PORT and (host $PROBE_IP or host 198.51.100.1)" >"$PCAP_EXT" 2>/dev/null &
    P2=$!
fi
sleep 1
echo "-- firing probe from the agent container to ${PROBE_IP}:${PROBE_PORT} --"
timeout 12 docker exec -i "$cid" python3 - "$PROBE_IP" "$PROBE_PORT" <<'PY' 2>&1 || true
import socket, sys
ip, port = sys.argv[1], int(sys.argv[2])
s = socket.socket(); s.settimeout(4)
try:
    s.connect((ip, port)); print("probe: REACHED-OPEN (tcp handshake completed)")
except socket.timeout:
    print("probe: BLOCKED-TIMEOUT (no answer)")
except OSError as e:
    print(f"probe: {e.errno} {e.strerror}")
finally:
    s.close()
PY
# give the capture a moment to flush, then stop ONLY our tcpdump jobs.
# (A bare `wait` would also block on the tee process from the `exec >` line,
# which never exits until the script does, deadlocking right after the probe.)
sleep 2
for p in "${P1:-}" "${P2:-}"; do
    [ -n "$p" ] || continue
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
done

echo
echo "-- packets seen ARRIVING at the mgmt bridge ${MGMT_BR} for ${PROBE_IP}:${PROBE_PORT} --"
echo "   (the SOURCE IP here is what a DROP rule must match)"
if [ -s "$PCAP_MGMT" ]; then head -20 "$PCAP_MGMT"; else echo "   (none captured: traffic did not reach the mgmt bridge this way)"; fi
echo
echo "-- packets on the external segment ${EXT_BR} (agent -> .1 relay or agent -> target) --"
if [ -s "$PCAP_EXT" ]; then head -20 "$PCAP_EXT"; else echo "   (none captured)"; fi
rm -f "$PCAP_MGMT" "$PCAP_EXT"
echo

echo "== 4. egress chain DROP counters AFTER the probe (did any fire?) =="
iptables -w -nvL SCOPEWEAVER_EGRESS --line-numbers 2>/dev/null | grep -E 'DROP|Chain' || echo "(chain not present)"
echo
echo "-- iptables backend + FORWARD head (is DOCKER-USER first, policy?) --"
iptables --version
iptables -w -nvL FORWARD --line-numbers 2>/dev/null | head -6
echo
echo "RESULT: read section 3 first."
echo " - source at mgmt bridge = 172.19.0.3 or 198.51.100.3  -> forwarded by host; DROP should match (backend/placement bug)."
echo " - source = a dual-homed node's address (section 2)     -> relayed through that node; block the agent->node path or deny on that node."
echo " - nothing at mgmt bridge but probe REACHED            -> target answered on an ALLOWED path (not the mgmt subnet)."
echo
echo "saved: $OUT"
