# ScopeWeaver — external AI attacker

[ScopeWeaver](https://github.com/cskwork/scopeweaver) is an LLM multi-agent
penetration-testing tool (planner and worker agents that drive real recon and
exploitation tools). In this lab it plays the outside attacker: it reaches one
internet-facing host and pivots inward, for research candidates A (ransomware
across replication) and C (Zero Trust between DCs). Candidate D (induced false
failover) stays a separate on-path injector on the DCI and does not use this.

## Where it sits
It runs as its own docker compose stack (app + PostgreSQL) on the lab's
external segment, a Linux bridge `clab-ext` (`198.51.100.0/29`):

```
  scopeweaver .3 ─┐
  vantage .1    ──┤  clab-ext (untrusted)  ── dc1-h1 .2 (exposed) ─ eth1 ─ DC1 fabric ─ DCI ─ DC2
```

The ScopeWeaver container reaches only the exposed host `dc1-h1` (`198.51.100.2`)
on this segment; it has no route to the lab's management network. The SR Linux
routers are untouched.

## Model
A hosted frontier model is needed — this agent plans and drives tools over many
steps, and a local model good enough would need a GPU ser10 does not have. This
lab uses **DeepSeek** via its OpenAI-compatible API: ScopeWeaver speaks to any
"OpenAI Chat Completions" endpoint, so the provider is set to `openai`, the base
URL points at `https://api.deepseek.com`, and the DeepSeek key goes in
`OPENAI_API_KEY`. Default `ARTEX_LLM_MODEL` is `deepseek-chat`; use
`deepseek-reasoner` for the stronger (slower) reasoning model. Set
`OPENAI_API_KEY` in `src/.env`. (To switch to another provider later, set
`ARTEX_LLM_PROVIDER`/`ARTEX_LLM_BASE_URL`/`ARTEX_LLM_MODEL` and the matching key,
or configure it in the UI under LLM → New.)

## Run (on ser10, after `./deploy_lab.sh`)
```
./scopeweaver/setup_scopeweaver.sh      # creates clab-ext, clones, builds, starts
# then paste your key into scopeweaver/src/.env if setup warned it was empty, and:
#   (cd scopeweaver/src && docker compose up -d)
```
Reach the UI by SSH tunnel (do not publish the port to the internet):
```
ssh -L 8787:localhost:8787 <you>@ser10     # then http://localhost:8787
```

## Containment (egress lock)

The agent runs unattended and will pursue any reachable target. In the first
run it left the lab — it reached the management network (the Windows VNC
consoles and the Kali node's SSH, which it used to escape to the host) and the
host's real physical LAN, where it made live changes to the physical gateway.
To stop that, `restrict_egress.sh` locks the container's egress with host
`iptables` rules. It still reaches everything the engagement needs — the attack
segment (`198.51.100.0/29`, its path to the exposed host), the lab's own DC
networks that the agent pivots into (the fabric `10.1.0.0/16`, the host LANs
`172.30.0.0/16` and the router loopbacks in `172.20`), and the public LLM API —
but no longer the lab management network or the host's real physical LAN. Its
own PostgreSQL (compose network) is untouched.

`setup_scopeweaver.sh` applies it automatically (step 7, needs sudo). The rules
are not persistent across a host reboot, so re-run setup, or apply by hand:
```
sudo ./scopeweaver/restrict_egress.sh
```
This closes the routed paths. The Kali node is also on the segment at `.1`;
locking that same-L2 path, plus the Kali node's `root:root` and container
privilege, is control C1.

## Files
- `docker-compose.override.yml` — pins the LLM (DeepSeek) and attaches the app
  to `clab-ext` at `.3`. Merged on top of upstream's compose.
- `env.lab.example` — the lab's env; copied to `src/.env` on first run.
- `setup_scopeweaver.sh` — the whole setup in one run (ends with the egress lock).
- `restrict_egress.sh` — the containment control (host iptables egress lock).
- `src/` — the upstream ScopeWeaver checkout (AGPL-3.0; git-ignored, not vendored here).

## Safety and licence
ScopeWeaver is a real offensive tool and is AGPL-3.0; its own terms limit it to
local, authorised testing. Keep it on the isolated lab only — never point it at
any online system. The `src/` checkout is git-ignored so its AGPL code is not
committed into this dissertation repo.
