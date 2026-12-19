#!/usr/bin/env bash
# netbox_status.sh
#
# Checks why NetBox is not answering on http://localhost:8000, and tries to
# bring it up. deploy_lab.sh needs NetBox before it can push router configs.
#
# It will (a) report the state of the NetBox containers, (b) start them if they
# are down, (c) wait for the login page to answer, and (d) if it still does not,
# show the recent logs so the cause is visible. Output is saved to results/.
#
# Usage:  bash tools/host/netbox_status.sh     (run as your normal user)

set -u
cd "$(dirname "$(readlink -f "$0")")/../.." || exit 1   # repo root
mkdir -p results
ts="$(date +%Y%m%d_%H%M%S)"
OUT="results/netbox_status_${ts}.txt"
exec > >(tee "$OUT") 2>&1

URL="http://localhost:8000/login/"
line() { printf '\n==== %s ====\n' "$1"; }

echo "NetBox status check   Host: $(hostname)   $(date -u '+%Y-%m-%d %H:%M:%SZ')"

if ! docker info >/dev/null 2>&1; then
    echo "Cannot talk to Docker. Start it first: sudo systemctl start docker"
    exit 1
fi

line "1. Current NetBox containers"
if [ -d netbox ]; then
    ( cd netbox && docker compose ps 2>&1 )
else
    echo "no netbox/ directory in the repo root ($(pwd))"
fi

line "2. Does the login page answer right now?"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL" 2>/dev/null)"
echo "GET $URL -> HTTP ${code:-none}"

if [ "${code:-000}" = "200" ] || [ "${code:-000}" = "302" ]; then
    echo "NetBox is already up. Export the token and run ./deploy_lab.sh:"
    echo "    export NETBOX_URL='http://localhost:8000'"
    echo "    export NETBOX_TOKEN='<your token>'"
    echo "Saved to $OUT"
    exit 0
fi

line "3. Starting NetBox (docker compose up -d)"
( cd netbox && docker compose up -d 2>&1 )

line "4. Waiting up to 4 minutes for the login page"
up=""
for i in $(seq 1 48); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL" 2>/dev/null)"
    if [ "${code:-000}" = "200" ] || [ "${code:-000}" = "302" ]; then
        echo "NetBox is up after ~$((i*5))s (HTTP $code): http://localhost:8000 (admin / admin)"
        up=1; break
    fi
    sleep 5
done

if [ -z "$up" ]; then
    line "5. Still not answering: container state and recent logs"
    ( cd netbox && docker compose ps 2>&1 )
    echo
    echo "-- last 40 log lines of the netbox app container --"
    nb="$(cd netbox && docker compose ps -q netbox 2>/dev/null | head -1)"
    if [ -n "${nb:-}" ]; then
        docker logs --tail 40 "$nb" 2>&1
    else
        echo "(could not find the netbox app container; 'docker compose ps' above shows what exists)"
    fi
    echo
    echo "Push this file and I will read the cause."
fi
echo
echo "Saved to $OUT"
