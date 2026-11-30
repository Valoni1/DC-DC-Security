# Netbox + NetReplica + Containerlab
This lab aims to demonstrate how Containerlab can be used to create virtual replicas (Digital Twins) of your production network for lab use-cases.
Included in this lab are all the resources needed to deploy Netbox with seed data, configuration to use NetReplica to create a Containerlab topology file that creates a digital twin of the "Pod 1" and higher network elements. There is also a python script and associated templates required to perform basic configuration management of this network.

The demo described below goes through deploying these components and an illustration of how you can use Netbox and Containerlab to test a real-world operational process (changing IGPs) without downtime.

This is our sample network we'll be using:
![Sample network with global OSPF backbone area](images/sample-network-initial.png)

## Requirements
* Ubuntu 22.04.4 LTS (or newer) OS
* Python 3.x (preferably 3.10) installed
* Python package `pyenv` installed in the system path
* Containerlab v0.51 or newer
* Docker 25.0 or newer and Docker Compose CLI Plugin

To install Containerlab, please follow the documented process: [containerlab.dev] (https://containerlab.dev/install/#install-script)

### Tested Software Versions
We have tested this lab on the following software versions:
* Ubuntu 22.04.4 LTS
* Containerlab v0.51.2
* Docker Engine (Community) 25.0.3
* Docker Compose (CLI Plugin) v2.24.5

## Running the Lab

### 1 - Clone and install the environment
```bash
> git clone https://github.com/srl-labs/netbox-nrx-clab
> cd netbox-nrx-clab
```

Then install the python virtual environment by running:
```
> ./1_create_venv.sh
```

Then activate the environment:
```
> source venv/bin/activate
```

### 2 - Install NetReplica (NRX)
Run the following:
```
> ./2_install_nrx.sh
```

The output should show the NetReplica repo being cloned along with the nested templates repository.

### 3 - Install Netbox
Run this from the repo root:
```
> ./3_deploy_netbox.sh
```
It starts NetBox with Docker Compose and waits until the UI answers at http://localhost:8000. The first run pulls the images and loads `netbox/netbox_seed.sql`, which takes a few minutes. To check the containers yourself, run `docker compose ps` from inside the `netbox` directory (from anywhere else it shows nothing). All of them should be `healthy`.

If nothing comes up:
* Docker needs to be running and usable by your user (`docker info` should work without errors). Otherwise run the script with `sudo`, or add yourself to the `docker` group and log in again.
* `cd netbox && docker compose logs netbox` shows why NetBox itself isn't starting.
* The seed data only loads into an empty database. To start again from scratch, run `cd netbox && docker compose down -v` (this deletes all NetBox data), then rerun the script.

Log in at http://localhost:8000 with username `admin` and password `admin`.

The scripts in this repo read the NetBox URL and API token from the environment, never from files. Create your own token, because the one in the seed data is public:
1. In NetBox, open the user menu at the top right (admin), then **API Tokens**, then **Add a Token**.
2. Leave **Write enabled** ticked and save, then copy the key.
3. In the terminal you'll run the next steps from:
```
> export NETBOX_URL='http://localhost:8000'
> export NETBOX_TOKEN='<the key you copied>'
```
Then delete the old seed token (`69205bb4...`) from the same **API Tokens** page. Steps 4 and 5, the `Makefile` targets and the `*_dc1_dc2.py` / `set_*.py` helpers all use these two variables. Export them again in each new terminal.

### 4 - Run NetReplica 
Now run the NetReplica tool, `nrx` with some parametres defined in `nrx.conf`. NRX will talk to Netbox via it's API, query the `SYD1` site and built a Containerlab topology file based on the devices that have the `demo` tag attached to them. The output will be the `SYD1.clab.yaml` file in the root directory.

```
> ./4_run_nrx.sh
Reading platform map from: ./platform_map.yaml
Connecting to NetBox at: http://localhost:8000
Fetching devices from sites: ['SYD1']
Created clab topology: .//SYD1.clab.yaml
To deploy this topology, run: sudo -E clab dep -t .//SYD1.clab.yaml
```

If you inspect the `SYD1.clab.yaml` file, you'll see what's been built. We have SR-Linux Superspine, Spine and Leaf nodes all connected in the correct topology to match Netbox.


### 5 - Deploy the Digital Twin
Now create the Containerlab network by running deploy:
```
> clab deploy
```
This step may take a few minutes as the 6 nodes spin up. Once you're presented with the table below, you're good to go.
```
+---+------------------------+--------------+------------------------------+---------+---------+-----------------+----------------------+
| # |          Name          | Container ID |            Image             |  Kind   |  State  |  IPv4 Address   |     IPv6 Address     |
+---+------------------------+--------------+------------------------------+---------+---------+-----------------+----------------------+
| 1 | clab-SYD1-graphite     | 49994af28e63 | netreplica/graphite:latest   | linux   | running | 172.20.20.9/24  | 2001:172:20:20::9/64 |
| 4 | clab-SYD1-syd1-pd1-l1  | 7bae773ae0c7 | ghcr.io/nokia/srlinux:latest | srl     | running | 172.20.20.7/24  | 2001:172:20:20::7/64 |
| 5 | clab-SYD1-syd1-pd1-l2  | 9dda492df74d | ghcr.io/nokia/srlinux:latest | srl     | running | 172.20.20.5/24  | 2001:172:20:20::5/64 |
| 6 | clab-SYD1-syd1-pd1-sp1 | 4ec29e6e7a70 | ghcr.io/nokia/srlinux:latest | srl     | running | 172.20.20.6/24  | 2001:172:20:20::6/64 |
| 7 | clab-SYD1-syd1-pd1-sp2 | 665f5131ed5c | ghcr.io/nokia/srlinux:latest | srl     | running | 172.20.20.8/24  | 2001:172:20:20::8/64 |
| 8 | clab-SYD1-syd1-ss1     | 64cab8f5416d | ghcr.io/nokia/srlinux:latest | srl     | running | 172.20.20.4/24  | 2001:172:20:20::4/64 |
| 9 | clab-SYD1-syd1-ss2     | 217147faf77d | ghcr.io/nokia/srlinux:latest | srl     | running | 172.20.20.10/24 | 2001:172:20:20::a/64 |
+---+------------------------+--------------+------------------------------+---------+---------+-----------------+----------------------+
```

You'll notice there is an additional service there - `clab-SYD1-graphite`. This is a neat extra added by NetReplica - this is a UI accessible on `http://localhost:8080/graphite` that will show you the topology as generated by NRX and live in Containerlab.

You can also login to each device to see it's base config - e.g.:
```
> ssh admin@clab-SYD1-syd1-pd1-l1
Password: *********
Last login: Fri Feb 23 00:42:44 2024 from 2001:172:20:20::1
Using configuration file(s): ['/home/admin/.srlinuxrc']
Welcome to the srlinux CLI.
Type 'help' (and press <ENTER>) if you need any help using this.

--{ + running }--[  ]--
A:syd1-pd1-l1#
```
The default password for SR-Linux in this lab is `NokiaSrl1!`.

### 6 - Push configuration into the network
Included in this repo is a python script that can render templates and push configuration to the network. The script queries Netbox via it's API and configures interfaces (physical attributes, logical attributes and IPs) as well as protocols (OSPF, IS-IS and BGP). Based on the device role assigned to a device in Netbox, the correct template is chosen, rendered and pushed to the device with a diff of the changes.

```
> ./5_run_config_mgmt.sh
28-Feb-24 04:36:52 INFO # ### Network Configurator ###
28-Feb-24 04:36:52 INFO # Template Path: ./templates
28-Feb-24 04:36:52 INFO # Config Output Path: ./configs
28-Feb-24 04:36:52 INFO # Config Only: False
28-Feb-24 04:36:52 INFO # Commit: true
28-Feb-24 04:36:52 INFO # Diff: True
<further output with diffs >
```

The diffs in the above output should indicate to you what has changed. Try logging into some devices and check their protocol status. For SR-Linux you can run `show network-instance default protocols ospf neighbor` and `show network-instance default protocols bgp neighbor` to see neighbour status.

### 7 - Test a change using Netbox
The scenario we want to test in this lab is migrating from OSPF as our IGP globally, to isolated IS-IS instances that exist within the pod only. This is much more scalable and will reduce the control-plane processing required when participating in a global OSPF process. 

This is the final state we want to move to:
![Sample network using IS-IS instances in each pod](images/sample-network-final.png)

We will use device-level tagging in Netbox to inform our configuration management templates of which devices we want to change. 

Go into Netbox and apply the `isis=initial` tag to the two leaf and two spine nodes:
![Netbox devices with isis=initial tags](images/nb-initial-tags.png)

Now run the configuration management script again:
```
> ./5_run_config_mgmt.sh
28-Feb-24 04:36:52 INFO # ### Network Configurator ###
28-Feb-24 04:36:52 INFO # Template Path: ./templates
28-Feb-24 04:36:52 INFO # Config Output Path: ./configs
28-Feb-24 04:36:52 INFO # Config Only: False
28-Feb-24 04:36:52 INFO # Commit: true
28-Feb-24 04:36:52 INFO # Diff: True
<further output with diffs >
```

Once again, you should have some diffs that indicate that IS-IS configuration is being added to the l1, l2, sp1 and sp2 nodes.

Login to any of these devices to confirm:
```
--{ + running }--[  ]--
A:syd1-pd1-sp1# show network-instance default protocols isis adjacency
-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------
Network Instance: default
Instance        : 0
Instance Id     : 0
+----------------+--------------------+-----------------+------------+--------------+-------+--------------------------+--------------------+
| Interface Name | Neighbor System Id | Adjacency Level | Ip Address | Ipv6 Address | State |     Last transition      | Remaining holdtime |
+================+====================+=================+============+==============+=======+==========================+====================+
| ethernet-1/1.0 | 0001.7220.1101     | L2              | 10.0.0.25  | ::           | up    | 2024-02-27T05:08:31.700Z | 20                 |
| ethernet-1/2.0 | 0001.7220.1102     | L2              | 10.0.0.27  | ::           | up    | 2024-02-27T05:08:31.700Z | 22                 |
+----------------+--------------------+-----------------+------------+--------------+-------+--------------------------+--------------------+
Adjacency Count: 2
```
We have some IS-IS adjacencies!

Now confirm we have OSPF and IS-IS routes in the routing table:
```
A:syd1-pd1-sp1# show network-instance default route-table ipv4-unicast prefix 172.20.1.12/32
------------------------------------------------------------------------------------------------------
IPv4 unicast route table of network instance default
------------------------------------------------------------------------------------------------------
+----------------------+------+-----------+---------+--------+-----------+-------------+-------------+
|        Prefix        |  ID  |   Route   | Active  | Metric |   Pref    |  Next-hop   |  Next-hop   |
|                      |      |   Type    |         |        |           |   (Type)    |  Interface  |
|                      |      |           |         |        |           |             |             |
|                      |      |           |         |        |           |             |             |
+======================+======+===========+=========+========+===========+=============+=============+
| 172.20.1.12/32       | 0    | isis      | False   | 20     | 18        | 10.0.0.25   | ethernet-   |
|                      |      |           |         |        |           | (direct)    | 1/1.0       |
| 172.20.1.12/32       | 0    | ospfv2    | True    | 8      | 10        | 10.0.0.8    | ethernet-   |
|                      |      |           |         |        |           | (direct)    | 1/27.0      |
+----------------------+------+-----------+---------+--------+-----------+-------------+-------------+
```

Now we have both OSPF and IS-IS prefixes. Currently the OSPF prefix is in use, but the IS-IS prefix has the higher protocol preference.
Once we remove OSPF, the IS-IS prefix should be made active - so lets do that.

Now go into Netbox again, remove the `isis=initial` tag and add the `isis=final` tag. 
![Netbox devices with isis=final tags](images/nb-final-tags.png)

Now run the configuration management again:
```
> ./5_run_config_mgmt.sh
28-Feb-24 04:36:52 INFO # ### Network Configurator ###
28-Feb-24 04:36:52 INFO # Template Path: ./templates
28-Feb-24 04:36:52 INFO # Config Output Path: ./configs
28-Feb-24 04:36:52 INFO # Config Only: False
28-Feb-24 04:36:52 INFO # Commit: true
28-Feb-24 04:36:52 INFO # Diff: True
<further output with diffs >
```

You should see diffs indicating OSPF is being removed. Once again, login to your device of choice - you should see only IS-IS routes in the routing table and the BGP neighbours should show a consistent uptime. This is because the OSPF routes have been withdrawn and the IS-IS routes have taken over as active - the process was entirely hitless to overlay traffic signalled with BGP for this pod.

Test success!!

## DC1/DC2 topology
The dissertation lab splits the fabric into two independent data centres, DC1 and DC2, joined by two DCI links between `dc1-dci-r1` and `dc2-dci-r1` (`ethernet-1/3` primary, `ethernet-1/4` backup). NetBox is prepared with these scripts, in order (each supports `--dry-run`):

```
> export NETBOX_URL="http://localhost:8000" NETBOX_TOKEN="<token>"
> python3 restructure_dc1_dc2.py   # Sites DC1/DC2, per-DC superspines, DCI routers
> python3 cable_dc1_dc2.py         # cabling, including the DCI link
> python3 set_role_platforms.py    # per-role platforms for nrx memory sizing
> python3 rename_dc1_dc2.py        # syd1-pdN-* leaves/spines -> dcN-*
> python3 prune_netbox_dc1_dc2.py  # deletes DC1/DC2 devices, cables and addresses the plan no longer has
> python3 add_hosts_dc1_dc2.py     # Linux and Windows end hosts, cabled to their leaves
> python3 cable_from_plan_dc1_dc2.py  # cables any plan link NetBox lacks (e.g. the second DCI link)
> python3 assign_ips_dc1_dc2.py    # makes NetBox match ip_plan_dc1_dc2.yaml
> python3 tag_dc1_dc2.py           # tags every DC1/DC2 device "demo" so nrx and configure.py include it
> ./4_run_nrx.sh                   # regenerates DC1-DC2.clab.yaml
> ./deploy_lab.sh                 # redeploys the lab, configures routers and hosts, checks dc1-h1 -> dc2-h1
```

Since November 2026 each DC has one leaf (`dcN-l1`), one spine (`dcN-sp1`), one superspine (`dcN-ss1`) and one DC gateway (`dcN-dci-r1`), 8 SR Linux routers in all (about 16 GB), and one Linux and one Windows host. Both DCI links stay, so DCI failover works as before. The other leaves, spines and superspines, the Linux hosts on the removed leaves and DVWA were removed to free memory on the lab host for other simulations; `slim_lab.sh` made that change on the lab in one run. The addresses that remain are unchanged.

`deploy_lab.sh` deploys the Windows hosts with the rest of the lab when `/dev/kvm` and `windows/win2022.iso` are present, and leaves them out with a warning otherwise; `--without-windows` leaves them out on purpose. It runs `sudo clab dep`, `./5_run_config_mgmt.sh`, `configure_hosts_dc1_dc2.py` and `check_hosts_dc1_dc2.py` in turn.

All lab addressing (loopbacks, fabric /31s, the DCI link, host /28s) is defined in `ip_plan_dc1_dc2.yaml`; edit it and re-run `assign_ips_dc1_dc2.py` to change an address.

`configure.py` picks templates by device role, including the DC gateways (`dc_gateway_*.j2` on SR Linux, `dc_gateway_complete.j2` on SR OS). BGP AS numbers per DC N are 6500N for leaves and spines, 6510N for superspines and 6520N for DC gateways, so the DCs exchange routes over eBGP on the DCI link while OSPF stays inside each DC. Add `--configs-only true` to `configure.py` to only render the configs into `config_mgmt/configs`.

### DCI failover
The two DCI links run eBGP side by side. On the primary (`ethernet-1/3`) the import policy `dci-import-primary` sets local preference 200, so both DCs send traffic over it while it is up; the backup (`ethernet-1/4`) takes over when the primary's BGP session drops. BFD runs on both DCI sessions with fast-failover. SR Linux in a container will not run BFD faster than 1 s, so a silent failure is detected in about 3 s (1 s x 3) instead of the 90 s BGP hold timer.

`measure_failover.py` measures it: it sends 100 pings a second from `dc1-h1` to `dc2-h1`, breaks the primary link part-way through, and reports lost packets, the outage, how long BGP took to notice, and how many packets crossed each DCI link. It then repairs the link and appends a row to `results/failover_results.csv`.

```
> sudo python3 measure_failover.py               # silent failure: link up, carries nothing (tc netem, both ends)
> sudo python3 measure_failover.py --fail down   # primary port shut on dc1-dci-r1
> sudo python3 measure_failover.py --fail none   # baseline, no failure
```

### End hosts
Each DC has one Linux host, `dcN-h1` on `dcN-l1` `ethernet-1/1` (containerlab kind `linux`, image `netreplica/ubuntu-host`), and one Windows host, `dcN-w1` on `dcN-l1` `ethernet-1/2`. Every host sits in its own /28 from `172.30.N.0/24` with the leaf as its gateway (see `hosts:` in `ip_plan_dc1_dc2.yaml`). Leaves advertise the /28s into OSPF as passive interfaces, and the DC gateways export `172.30.N.0/24` over the DCI next to the loopbacks, so hosts in DC1 reach hosts in DC2:

```
> docker exec clab-DC1-DC2-dc1-h1 ping -c 3 172.30.2.2
```

The Windows hosts run Windows Server 2022 (evaluation) as a QEMU VM inside a `dockurr/windows` container. They need `/dev/kvm` on the lab host and about 5 GB of RAM each. Both VMs install from one ISO on the lab host, so download the Windows Server 2022 evaluation ISO (free for 180 days) once from the [Microsoft Evaluation Center](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2022) and save it as `windows/win2022.iso` before deploying; containerlab refuses to deploy without it. The first deploy installs Windows, which takes a while; follow it with `docker logs -f clab-DC1-DC2-dc1-w1` or in a browser at `http://<container mgmt IP>:8006`. The disk is kept under `windows/<host>/` next to the topology file (ignored by git), so later deploys boot straight into the installed system. Default login: `Docker` / `admin`. The VM sits behind NAT in its container: traffic to the container's `172.30.N.98` address is forwarded to Windows, and Windows' own traffic leaves from that address. Windows' firewall blocks inbound ping until you allow it (for example `netsh advfirewall firewall add rule name=ICMPv4 protocol=icmpv4:8,any dir=in action=allow`).

### External AI attacker (ScopeWeaver)
The lab has an external, untrusted segment (`198.51.100.0/29`) outside both DCs, built as a Linux bridge named `clab-ext`. Three members share it: a Kali manual-attacker node `attacker` (`.1`), the exposed host `dc1-h1` through its second interface `eth2` (`.2`), and the ScopeWeaver AI stack (`.3`). The exposed host is the only member with a foot in the lab, so an attacker reaches the DCs only through `dc1-h1` and then pivots inward across the fabric and the DCI (into DC2 via DC1). The routers are not touched, so the candidate-D failover (the BFD/BGP injector on the DCI links) is independent of it.

The segment is containerlab-only: it is not in NetBox, so `prune`/`add_hosts`/`assign_ips` ignore it. The `attacker` and `clab-ext` nodes are defined in `DC1-DC2.clab.yaml`, the vantage and exposed-host addresses are set by containerlab `exec`, and the segment is described under `external:` in `ip_plan_dc1_dc2.yaml`. `deploy_lab.sh` creates the `clab-ext` bridge (as a docker network) before deploying, so the `kind: bridge` node has its bridge and the ScopeWeaver stack can join the same L2.

[ScopeWeaver](https://github.com/cskwork/scopeweaver) (the LLM multi-agent pentester: Go backend, PostgreSQL, Next.js UI on port 8787, driven by an LLM API key or a local model) runs as its own docker compose stack on the `clab-ext` segment at `198.51.100.3`, not inside the `attacker` node, which is a Kali box (built as `lab-kali:latest` from `kali/Dockerfile` by `deploy_lab.sh`) used for manual attacks alongside the AI one. Its setup lives under `scopeweaver/` (see `scopeweaver/README.md`): `setup_scopeweaver.sh` creates the bridge, clones ScopeWeaver into `scopeweaver/src/` (git-ignored), and brings the stack up with the lab env and a compose override that pins it to `.3`. The lab drives it with DeepSeek via its OpenAI-compatible API (`ARTEX_LLM_PROVIDER=openai`, base URL `https://api.deepseek.com`, model `deepseek-chat`, key in `OPENAI_API_KEY`), with the container's egress allowed to the LLM API only and no route to the management network. ScopeWeaver is AGPL-3.0 and its own terms limit it to local, authorised testing, which this isolated lab satisfies; it must never reach an online system.

### Security controls
The first ScopeWeaver run exposed weaknesses that are now addressed as discrete, individually re-testable controls:

- **Containment (egress lock).** The ScopeWeaver container's host egress is locked so it reaches only its attack path and the LLM API, not the management network or the host's physical LAN. See `scopeweaver/restrict_egress.sh` and `scopeweaver/README.md`.
- **C1 — key-only host SSH.** The exposed Linux hosts (`dc1-h1`, `dc2-h1`) no longer carry a default `root:root` password; they accept SSH with the lab operator's key only. `deploy_lab.sh` generates the operator keypair once into `secrets/` (git-ignored) and `harden_hosts_dc1_dc2.py` installs the public key, disables password and root-password login, and locks the root password. Manage the hosts with the key (`ssh -i secrets/lab_operator_key root@<host>`) or `docker exec`; the AI attacker has no key. Re-running the engagement should no longer yield the initial foothold.


