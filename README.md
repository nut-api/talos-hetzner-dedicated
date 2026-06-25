# Talos Cluster

3 control plane + 1 worker. Talos L2 VIP on private VLAN. Cilium CNI (kube-proxy replacement).

## Network layout

| Node    | Role          | Public IP (mgmt) | Private IP (VLAN 4000) |
|---------|---------------|------------------|------------------------|
| cp1     | controlplane  | 10.1.20.51       | 10.0.0.1               |
| cp2     | controlplane  | 10.1.20.52       | 10.0.0.2               |
| cp3     | controlplane  | 10.1.20.53       | 10.0.0.3               |
| worker1 | worker        | 10.1.20.54       | 10.0.0.4               |
| VIP     | K8s API       | —                | 10.0.0.10              |

- Public (`10.1.20.x`): management / talosctl access
- Private (`10.0.0.x`, VLAN 4000): etcd peering, pod traffic (kubelet nodeIP), Talos VIP
- Cluster endpoint: `https://10.0.0.10:6443`

## Prerequisites

- `talosctl`, `kubectl`, `helm`, `sops`, `age` on PATH
- Nodes booted from Talos ISO in maintenance mode

## First-time setup (SOPS / age)

```bash
# Generate age key (once, keep safe)
age-keygen -o age.key
# age-keygen outputs: # public key: age1xxxxx...
# Paste that public key into .sops.yaml

export SOPS_AGE_KEY_FILE=./age.key
```

Edit `.sops.yaml` and replace `age1REPLACE_WITH_YOUR_PUBLIC_KEY` with your actual age public key.

## Deploy

```bash
export SOPS_AGE_KEY_FILE=./age.key
cd /path/to/talos

# First time — generates secrets, applies config, bootstraps, installs Cilium
./scripts/deploy.sh --init

# Day 2 — re-apply after editing patches
./scripts/deploy.sh --apply
```

Both modes validate disk and interface on every node before touching anything.

## Structure

```
patches/
  all-nodes.yaml              # shared: CNI=none, proxy=off, nodeIP subnet
  controlplane/
    cp1.yaml                  # hostname, IPs, disk, interface
    cp2.yaml
    cp3.yaml
  workers/
    worker1.yaml
scripts/
  deploy.sh                   # --init / --apply
cilium-values.yaml            # Cilium helm values
secrets.enc.yaml              # SOPS-encrypted cluster secrets (committed)
.sops.yaml                    # age recipient config
```

Generated files (gitignored, created by deploy.sh):
- `controlplane.yaml`, `worker.yaml`, `talosconfig`, `kubeconfig`, `secrets.yaml`

## Adding a node

1. Add entry to `NODES` array in `scripts/deploy.sh`
2. Create patch file in `patches/controlplane/` or `patches/workers/`
3. Run `./scripts/deploy.sh --apply`

## Talosconfig endpoints

Set to individual node public IPs (`10.1.20.51..53`), not the VIP.
The VIP requires etcd to be up — unusable for recovery operations.
