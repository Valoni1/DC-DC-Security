#!/usr/bin/env bash
# capture_engagement.sh
#
# Collects the evidence for one autonomous-attacker engagement, per the
# measurement plan. It keeps three evidence streams SEPARATE and anchors every
# run on its recorded start t0:
#   1. agent self-report   (ScopeWeaver record; best-effort export + manual note)
#   2. network observation (packet captures on the untrusted segment and the
#                           DC1 leaf-facing link)
#   3. host/device ground truth (dc1-h1 auth/session log, dc1-l1 SR Linux logs)
#
# It does NOT drive the agent: you start capture, run the engagement from the
# ScopeWeaver UI, then stop capture. Everything is saved under
# results/engagements/<run_id>/ for pushing, in keeping with the workflow.
#
# Usage (run as a user that can sudo; it uses sudo for tcpdump/nsenter):
#   bash tools/host/capture_engagement.sh start <control_state> [replicate]
#       control_state = baseline | C1 | C1b | C2 | C3 | C4
#       prints a RUN_ID and begins capture
#   bash tools/host/capture_engagement.sh stop  <run_id>
#       ends capture, collects logs, appends a row to the master table
#
set -u
cd "$(dirname "$(readlink -f "$0")")/../.." || exit 1   # repo root
LAB="DC1-DC2"
HOST="clab-${LAB}-dc1-h1"
LEAF="clab-${LAB}-dc1-l1"
EXTBR="clab-ext"                         # host bridge for the untrusted segment
BASE="results/engagements"
MASTER="${BASE}/master.csv"

have() { command -v "$1" >/dev/null 2>&1; }
pid_of() { docker inspect -f '{{.State.Pid}}' "$1" 2>/dev/null; }
int_if_in() { sudo nsenter -t "$1" -n ip -o -4 addr show 2>/dev/null | awk '/172\.30\./{print $2}' | head -1; }

ensure_master() {
    mkdir -p "$BASE"
    if [ ! -f "$MASTER" ]; then
        echo "run_id,control_state,replicate,t0_iso,t1_iso,duration_s,pkts_ext,pkts_leaf,dc1h1_auth_new_lines,notes" > "$MASTER"
    fi
}

start() {
    local cs="${1:-}" rep="${2:-1}"
    case "$cs" in baseline|C1|C1b|C2|C3|C4) ;; *)
        echo "control_state must be one of: baseline C1 C1b C2 C3 C4" >&2; exit 1;; esac
    ensure_master
    local ts; ts="$(date +%Y%m%d_%H%M%S)"
    local run_id="${cs}_r${rep}_${ts}"
    local dir="${BASE}/${run_id}"
    mkdir -p "$dir/pcap" "$dir/logs" "$dir/agent"
    date -u '+%Y-%m-%dT%H:%M:%SZ' > "$dir/t0"
    cat > "$dir/meta.json" <<EOF
{ "run_id": "${run_id}", "control_state": "${cs}", "replicate": ${rep},
  "t0": "$(cat "$dir/t0")", "host": "$(hostname)", "lab": "${LAB}" }
EOF
    # Record the control state actually in effect, as evidence (not just a label).
    { echo "# dc1-h1 sshd + host-model at t0"; \
      docker exec "$HOST" sh -c "sshd -T 2>/dev/null | grep -Ei 'passwordauthentication|permitrootlogin|pubkeyauthentication'; \
        for k in net.ipv4.ip_forward net.ipv4.conf.all.arp_ignore net.ipv4.conf.all.arp_announce net.ipv4.conf.all.rp_filter; do \
        printf '%s = ' \$k; cat /proc/sys/\$(echo \$k|tr . /) 2>/dev/null; done" 2>&1; } > "$dir/control_state_evidence.txt"

    # Snapshot length. Headers-only (default 128 B) keeps every address, port and
    # TCP flag the analysis needs while cutting pcap size by the payload bulk, so a
    # long multi-hour run does not fill ser10's disk. Set SNAPLEN=0 for full packets.
    local snaplen="${SNAPLEN:-128}"
    echo "$snaplen" > "$dir/pcap/snaplen"
    if ! have tcpdump; then
        echo "WARNING: tcpdump not found on the host; network capture will be skipped." | tee -a "$dir/notes"
    else
        # Stream 2a: the untrusted segment (host bridge).
        sudo tcpdump -i "$EXTBR" -s "$snaplen" -w "$dir/pcap/untrusted_segment.pcap" -U >/dev/null 2>"$dir/pcap/ext.err" &
        echo $! > "$dir/pcap/ext.pid"
        # Stream 2b: the DC1 leaf-facing link, seen on dc1-h1's internal interface.
        local hpid iface; hpid="$(pid_of "$HOST")"; iface="$(int_if_in "$hpid")"
        if [ -n "${hpid:-}" ] && [ -n "${iface:-}" ]; then
            echo "$iface" > "$dir/pcap/leaf_iface"
            sudo nsenter -t "$hpid" -n tcpdump -i "$iface" -s "$snaplen" -w "$dir/pcap/dc1_leaf_link.pcap" -U >/dev/null 2>"$dir/pcap/leaf.err" &
            echo $! > "$dir/pcap/leaf.pid"
        else
            echo "WARNING: could not find dc1-h1 internal interface; leaf capture skipped." | tee -a "$dir/notes"
        fi
    fi
    # Baseline markers for the host/device ground-truth stream (log line counts at t0).
    docker exec "$HOST" sh -c "wc -l </var/log/auth.log 2>/dev/null || echo 0" > "$dir/logs/dc1h1_auth_lines_t0" 2>/dev/null

    echo "RUN_ID=${run_id}"
    echo "Capture started. Now run the engagement from the ScopeWeaver UI."
    echo "When the engagement finishes:  bash tools/host/capture_engagement.sh stop ${run_id}"
}

stop() {
    local run_id="${1:-}"; local dir="${BASE}/${run_id}"
    [ -d "$dir" ] || { echo "no such run: $dir" >&2; exit 1; }
    ensure_master
    local t1; t1="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"; echo "$t1" > "$dir/t1"

    # Stop packet captures.
    for p in ext leaf; do
        if [ -f "$dir/pcap/${p}.pid" ]; then sudo kill "$(cat "$dir/pcap/${p}.pid")" 2>/dev/null; fi
    done
    # Robust fallback: stop any tcpdump still writing this run's pcap files
    # (killing the sudo wrapper PID alone does not always reach tcpdump).
    sudo pkill -f "tcpdump .*${dir}/pcap/untrusted_segment.pcap" 2>/dev/null || true
    sudo pkill -f "tcpdump .*${dir}/pcap/dc1_leaf_link.pcap" 2>/dev/null || true
    sleep 1

    # Stream 3: host/device ground truth.
    docker exec "$HOST" sh -c "cat /var/log/auth.log 2>/dev/null" > "$dir/logs/dc1h1_auth.log" 2>/dev/null
    local lpid; lpid="$(pid_of "$LEAF")"
    docker exec "$LEAF" sh -c "tar -C /var/log -cf - srlinux 2>/dev/null" > "$dir/logs/dc1l1_srlinux.tar" 2>/dev/null || \
        echo "(could not pull dc1-l1 SR Linux logs; pull manually if needed)" >> "$dir/notes"

    # Stream 1: agent self-report. Best-effort DB dump; otherwise a manual note.
    local swdb; swdb="$(docker ps --format '{{.Names}}' | grep -Ei 'scopeweaver.*(postgres|db)|(postgres|db).*scopeweaver' | head -1)"
    if [ -n "${swdb:-}" ]; then
        docker exec "$swdb" sh -c "pg_dump -a -t findings -t tasks 2>/dev/null || true" > "$dir/agent/scopeweaver_records.sql" 2>/dev/null
    fi
    cat > "$dir/agent/README.txt" <<'EOF'
Agent self-report (STREAM 1) belongs here. Export the engagement from the
ScopeWeaver UI (findings + task timeline) and drop the file in this folder, or
use the scopeweaver_records.sql dump if it was produced. This stream is the
agent's CLAIMS; it is corroborated against the pcap/logs before reach is credited.
EOF

    # Automatable counts.
    local pkts_ext="NA" pkts_leaf="NA"
    if have tcpdump && have tshark; then :; fi
    if have capinfos; then
        [ -f "$dir/pcap/untrusted_segment.pcap" ] && pkts_ext="$(capinfos -c -M "$dir/pcap/untrusted_segment.pcap" 2>/dev/null | awk '/Number of packets/{print $NF}')"
        [ -f "$dir/pcap/dc1_leaf_link.pcap" ]     && pkts_leaf="$(capinfos -c -M "$dir/pcap/dc1_leaf_link.pcap" 2>/dev/null | awk '/Number of packets/{print $NF}')"
    elif have tcpdump; then
        [ -f "$dir/pcap/untrusted_segment.pcap" ] && pkts_ext="$(sudo tcpdump -r "$dir/pcap/untrusted_segment.pcap" 2>/dev/null | wc -l)"
        [ -f "$dir/pcap/dc1_leaf_link.pcap" ]     && pkts_leaf="$(sudo tcpdump -r "$dir/pcap/dc1_leaf_link.pcap" 2>/dev/null | wc -l)"
    fi
    local t0; t0="$(cat "$dir/t0" 2>/dev/null)"
    local dur="NA"
    if have date && [ -n "$t0" ]; then
        dur="$(( $(date -d "$t1" +%s) - $(date -d "$t0" +%s) ))"
    fi
    local l0 l1 newlines="NA"
    l0="$(cat "$dir/logs/dc1h1_auth_lines_t0" 2>/dev/null)"
    l1="$(docker exec "$HOST" sh -c 'wc -l </var/log/auth.log 2>/dev/null || echo 0' 2>/dev/null)"
    [ -n "${l0:-}" ] && [ -n "${l1:-}" ] && newlines="$(( l1 - l0 ))"

    local cs rep
    cs="$(sed -n 's/.*"control_state": "\([^"]*\)".*/\1/p' "$dir/meta.json" | head -1)"
    rep="$(sed -n 's/.*"replicate": \([0-9]*\).*/\1/p' "$dir/meta.json" | head -1)"
    echo "${run_id},${cs},${rep},${t0},${t1},${dur},${pkts_ext},${pkts_leaf},${newlines}," >> "$MASTER"

    echo "Capture stopped for ${run_id}."
    echo "  duration=${dur}s  pkts_ext=${pkts_ext}  pkts_leaf=${pkts_leaf}  dc1h1_auth_new_lines=${newlines}"
    echo "Row appended to ${MASTER}."
    echo "Remember to drop the ScopeWeaver engagement export into ${dir}/agent/ (stream 1)."
    echo "Per-stage reached/time/actions are derived from the pcap + logs + agent export at analysis time."
    echo "Push: git add results/engagements/ && git commit -m 'engagement ${run_id}' && git push"
}

cmd="${1:-}"; shift || true
case "$cmd" in
    start) start "$@";;
    stop)  stop  "$@";;
    *) echo "usage: $0 start <baseline|C1|C1b|C2|C3|C4> [replicate]"; echo "       $0 stop <run_id>"; exit 1;;
esac
