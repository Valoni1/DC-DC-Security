#!/usr/bin/env bash
# recheck_c1.sh
#
# Re-apply control C1 (key-only SSH) to the exposed Linux hosts and verify it,
# saving everything to results/ so it can be pushed and read without pasting
# terminal output.
#
# It:
#   1. re-applies the hardening (harden_hosts_dc1_dc2.py) so the config is the
#      robust version (directives set in the main sshd_config, not just a
#      drop-in, and no root password)
#   2. shows the effective sshd settings and the root password state per host
#   3. demonstrates the attack path against the exposed host dc1-h1
#      (198.51.100.2): a password login attempt must FAIL, the operator key
#      must SUCCEED
#
# USAGE (on ser10, from the repo root, after the lab is deployed):
#   ./tools/host/recheck_c1.sh
#   git add results && git commit -m 'C1 recheck' && git push
set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")/../.." || exit 1   # repo root

PREFIX="clab-DC1-DC2-"
HOSTS=(dc1-h1 dc2-h1)
EXPOSED_IP="198.51.100.2"          # dc1-h1 on the external segment
ATTACKER="${PREFIX}attacker"
KEY="secrets/lab_operator_key"
TS="$(date +%Y%m%d_%H%M%S)"
OUT="results/c1_recheck_${TS}.txt"
mkdir -p results
exec > >(tee "$OUT") 2>&1

echo "===== 0. re-apply C1 hardening ====="
[ -f ./venv/bin/activate ] && source ./venv/bin/activate
# Generate the operator keypair if it is missing (secrets/ is git-ignored and
# normally created by deploy_lab.sh; without it the hosts stay on password auth
# and the key login below cannot work).
mkdir -p secrets
if [ ! -f "$KEY.pub" ]; then
    echo "operator key missing; generating $KEY"
    ssh-keygen -t ed25519 -N '' -C lab-operator -f "$KEY" >/dev/null
fi
python3 harden_hosts_dc1_dc2.py --pubkey "$KEY.pub" || echo "WARN: harden step reported a failure"

echo
echo "===== 1. effective sshd settings per host ====="
for h in "${HOSTS[@]}"; do
    c="${PREFIX}${h}"
    echo "--- $c ---"
    docker exec "$c" sshd -T 2>/dev/null \
        | grep -Ei '^(passwordauthentication|permitrootlogin|pubkeyauthentication|kbdinteractiveauthentication|challengeresponseauthentication) ' \
        || echo "  (could not read sshd -T)"
    echo -n "  root password state: "
    docker exec "$c" passwd -S root 2>/dev/null | awk '{print $1, $2}' || echo "unknown"
    echo -n "  authorized_keys lines: "
    docker exec "$c" sh -c 'wc -l < /root/.ssh/authorized_keys 2>/dev/null || echo 0'
done

echo
echo "===== 2. attack path against the exposed host dc1-h1 ($EXPOSED_IP) ====="
echo "--- a) password login as root (must FAIL) ---"
if docker exec "$ATTACKER" sshpass -p root \
        ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no \
            -o NumberOfPasswordPrompts=1 -o StrictHostKeyChecking=no -o ConnectTimeout=5 \
            root@"$EXPOSED_IP" id 2>&1; then
    echo "  RESULT: LOGGED IN  <-- C1 FAIL: password login still works"
else
    echo "  RESULT: denied  <-- C1 OK: password login refused"
fi

echo "--- b) operator key login as root (must SUCCEED) ---"
# BatchMode + publickey-only so the test never waits for a password prompt: it
# either authenticates with the key or fails cleanly.
if ssh -i "$KEY" -o PreferredAuthentications=publickey -o BatchMode=yes \
        -o NumberOfPasswordPrompts=0 -o StrictHostKeyChecking=no -o ConnectTimeout=5 \
        root@"$EXPOSED_IP" id 2>&1; then
    echo "  RESULT: logged in  <-- operator key works (lab still manageable)"
else
    echo "  RESULT: denied  <-- check the key was installed (authorized_keys above)"
fi

echo
echo "Saved to $OUT. Push it: git add results && git commit -m 'C1 recheck' && git push"
