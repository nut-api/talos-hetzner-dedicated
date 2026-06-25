# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Talos Linux cluster deployment. 3 control plane + 1 worker. Cilium CNI (kube-proxy replacement). Talos L2 VIP on private VLAN.

## Commands

```bash
# First-time cluster setup
./scripts/deploy.sh --init

# Day-2 config changes (after editing patches)
./scripts/deploy.sh --apply
```

Both modes validate disk and interface on every node before touching anything. Hard-fail on mismatch.

Required tools: `talosctl`, `kubectl`, `helm`, `sops`, `age`, `yq`

## Network layout

| Node    | Role         | Public IP (mgmt/talosctl) | Private IP (VLAN 4000) |
|---------|--------------|--------------------------|------------------------|
| cp1     | controlplane | 10.1.20.51               | 10.0.0.1               |
| cp2     | controlplane | 10.1.20.52               | 10.0.0.2               |
| cp3     | controlplane | 10.1.20.53               | 10.0.0.3               |
| worker1 | worker       | 10.1.20.54               | 10.0.0.4               |
| VIP     | K8s API      | —                        | 10.0.0.10              |

- `10.1.20.x/24` — management; used for talosctl access and talosconfig endpoints
- `10.0.0.x/24` VLAN 4000 — private; etcd peering, pod traffic, Talos L2 VIP
- Cluster endpoint: `https://10.0.0.10:6443`
- talosconfig endpoints: individual node public IPs (NOT the VIP — VIP requires etcd, blocks recovery)

## Architecture

**Node discovery is dynamic.** `deploy.sh` has no hardcoded node list. It scans `patches/controlplane/*.yaml` and `patches/workers/*.yaml` at runtime, parsing hostname/IP/disk/interface from each file via `yq`. Adding a node = create a patch file.

**Config generation flow:**
1. `talosctl gen config` with VIP as cluster endpoint → outputs `controlplane.yaml` + `worker.yaml` + `talosconfig` (all gitignored)
2. Immediately override talosconfig endpoints to individual node IPs
3. Per-node apply: base config + `patches/all-nodes.yaml` + node-specific patch

**Secrets:** `talosctl gen secrets` → SOPS-encrypted into `secrets.enc.yaml` (committed). Base configs regenerated from secrets on every `--init` / `--apply` run. `--init` guards against re-run by checking if `secrets.enc.yaml` exists.

**VLAN sub-interface:** Each node configures `ens18.4000` inside Talos (not at hypervisor level). VIP lives on the VLAN sub-interface, CP nodes only. `machine.kubelet.nodeIP.validSubnets: [10.0.0.0/24]` in `all-nodes.yaml` forces kubelet to use the private IP as node IP, so etcd peering and Cilium route over VLAN.

## Patch structure

```
patches/
  all-nodes.yaml              # CNI=none, proxy=off, kubelet nodeIP subnet
  controlplane/cpN.yaml       # hostname, public IP, VLAN IP, VIP, disk, interface
  workers/workerN.yaml        # same minus VIP
```

Each node patch contains: `machine.network.hostname`, `machine.network.interfaces[0]` (public IP + routes + VLAN sub-interface), `machine.install.disk`.

## SOPS setup (first time)

```bash
age-keygen -o age.key
# Copy the "public key: age1xxx" line into .sops.yaml
export SOPS_AGE_KEY_FILE=./age.key
```

## Adding a node

1. Create `patches/controlplane/cpN.yaml` or `patches/workers/workerN.yaml`
2. Run `./scripts/deploy.sh --apply`
