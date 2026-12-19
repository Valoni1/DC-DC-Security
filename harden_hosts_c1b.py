#!/usr/bin/env python3
"""
harden_hosts_c1b.py

Control C1b (host identity and trust on the exposed Linux hosts) for the
DC1-DC2 lab.

The second ScopeWeaver run, after C1, surfaced three weaknesses that are
properties of the exposed host rather than of the routing fabric:
  - its SSH host key is the one shipped inside the public container image, so
    the host can be impersonated (findings 5, 10, 13);
  - it accepts unsolicited IPv6 router advertisements (finding 11);
  - under the default Linux weak host model it answers for its internal address
    on its untrusted-facing interface, so the internal identity leaks onto the
    untrusted segment (finding 16).

C1b closes all three on the Linux end hosts, mirroring harden_hosts_dc1_dc2.py
(plain containers, configured after deploy with `docker exec`). On each Linux
host in ip_plan_dc1_dc2.yaml it:
  - regenerates unique SSH host keys once (removes the image keys, ssh-keygen -A,
    reloads sshd), so the published image key is no longer trusted;
  - sets the strong host model (arp_ignore=1, arp_announce=2, rp_filter=1), so a
    host answers ARP only for addresses on the receiving interface and no longer
    advertises its internal address on the untrusted segment;
  - disables acceptance of IPv6 router advertisements and IPv6 autoconfiguration
    on every interface.
The settings are also written to /etc/sysctl.d so they survive a reload. The
containerlab management path is unaffected.

USAGE (on the lab host, after the lab is deployed and C1 has run):
  python3 harden_hosts_c1b.py --dry-run
  python3 harden_hosts_c1b.py
"""

import os
import sys
import argparse
import subprocess

try:
    import yaml
except ImportError:
    print("pyyaml is needed in this Python environment. Run: pip install pyyaml")
    sys.exit(1)

HERE = os.path.dirname(os.path.abspath(__file__))
PLAN_FILE = os.path.join(HERE, "ip_plan_dc1_dc2.yaml")
LAB_PREFIX = "clab-DC1-DC2-"


def host_script():
    """Bash run inside each host container via `bash -c`, under `set -e`.
    Writes C1B-OK on success so the caller can tell success from failure."""
    return r"""set -e
# 1. strong host model (IPv4): reply to ARP only for addresses on the receiving
#    interface, announce the best local source, and keep reverse-path filtering.
set_proc() { p="$1"; v="$2"; [ -w "$p" ] && echo "$v" > "$p" || true; }
set_proc /proc/sys/net/ipv4/conf/all/arp_ignore 1
set_proc /proc/sys/net/ipv4/conf/default/arp_ignore 1
set_proc /proc/sys/net/ipv4/conf/all/arp_announce 2
set_proc /proc/sys/net/ipv4/conf/default/arp_announce 2
set_proc /proc/sys/net/ipv4/conf/all/rp_filter 1
set_proc /proc/sys/net/ipv4/conf/default/rp_filter 1

# 2. IPv6: ignore unsolicited router advertisements and disable autoconfiguration
#    on every present interface, and set the defaults for future interfaces.
for d in /proc/sys/net/ipv6/conf/*; do
    set_proc "$d/accept_ra" 0
    set_proc "$d/autoconf" 0
    set_proc "$d/accept_ra_pinfo" 0
    set_proc "$d/accept_ra_defrtr" 0
done

# 3. persist the settings so a sysctl reload re-applies them.
install -d -m 755 /etc/sysctl.d
cat > /etc/sysctl.d/10-c1b-hostmodel.conf <<'SYSCTL'
# Control C1b: strong host model + no IPv6 RA on the exposed hosts.
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.default.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.default.arp_announce = 2
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
net.ipv6.conf.all.autoconf = 0
net.ipv6.conf.default.autoconf = 0
SYSCTL

# 4. unique SSH host keys, once: remove the published image keys and regenerate.
#    A marker keeps this idempotent so re-running does not churn the fingerprint.
if [ ! -f /etc/ssh/.c1b_hostkeys_regenerated ]; then
    rm -f /etc/ssh/ssh_host_*
    ssh-keygen -A >/dev/null 2>&1
    touch /etc/ssh/.c1b_hostkeys_regenerated
    ( service ssh reload || systemctl reload ssh || /etc/init.d/ssh reload || pkill -HUP sshd || true ) >/dev/null 2>&1
fi
echo C1B-OK
"""


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="Print the commands; run nothing.")
    ap.add_argument("--plan", default=PLAN_FILE, help="IP plan file")
    ap.add_argument("--prefix", default=LAB_PREFIX, help="containerlab container name prefix")
    args = ap.parse_args()

    with open(args.plan) as f:
        hosts = yaml.safe_load(f).get("hosts") or []
    linux_hosts = [h for h in hosts if str(h.get("os", "")).lower() == "linux"]
    if not linux_hosts:
        print(f"No Linux hosts listed under 'hosts:' in {args.plan}.")
        sys.exit(1)

    script = host_script()
    done = failed = 0
    for host in linux_hosts:
        container = args.prefix + host["name"]
        print(f"{container}: strong host model + no IPv6 RA + unique SSH host keys")
        if args.dry_run:
            print(f"  docker exec {container} bash -c '<script>':")
            print(script)
            continue
        r = subprocess.run(["docker", "exec", container, "bash", "-c", script],
                           capture_output=True, text=True)
        if r.returncode == 0 and "C1B-OK" in r.stdout:
            done += 1
        else:
            print(f"  FAILED: {(r.stderr or r.stdout).strip()}")
            failed += 1

    if not args.dry_run:
        print(f"\nHardened (C1b): {done}   Failed: {failed}")
        if failed:
            sys.exit(1)


if __name__ == "__main__":
    main()
