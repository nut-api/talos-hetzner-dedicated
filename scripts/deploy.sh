#!/usr/bin/env bash
set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
CLUSTER_NAME="talos-prod"
VIP="10.0.0.10"
CLUSTER_ENDPOINT="https://${VIP}:6443"
TALOSCONFIG="./talosconfig"
SECRETS_ENC="./secrets.enc.yaml"
CILIUM_VERSION="1.18.0"
CILIUM_VALUES="./cilium-values.yaml"

# ── Helpers ───────────────────────────────────────────────────────────────────
die() { echo "ERROR: $*" >&2; exit 1; }

node_role()  { cut -d: -f1 <<< "$1"; }
node_name()  { cut -d: -f2 <<< "$1"; }
node_ip()    { cut -d: -f3 <<< "$1"; }
node_disk()  { cut -d: -f4 <<< "$1"; }
node_iface() { cut -d: -f5 <<< "$1"; }
node_patch() { cut -d: -f6- <<< "$1"; }  # f6- handles paths with colons

# Parse a patch file into a node entry: ROLE:NAME:IP:DISK:IFACE:PATCH_FILE
parse_patch() {
  local role=$1 file=$2
  local name ip disk iface
  name=$(yq  'select(.kind == "HostnameConfig") | .hostname'              "$file")
  ip=$(yq    'select(.kind == "LinkConfig") | .addresses[0].address'     "$file" | cut -d/ -f1)
  disk=$(yq  'select(.machine != null) | .machine.install.disk'          "$file")
  iface=$(yq 'select(.kind == "LinkConfig") | .name'                     "$file")
  echo "${role}:${name}:${ip}:${disk}:${iface}:${file}"
}

# Load nodes dynamically from patch files. Populates NODES and CP_IPS.
load_nodes() {
  NODES=()
  CP_IPS=()

  for f in $(ls patches/controlplane/*.yaml 2>/dev/null | sort); do
    local entry
    entry=$(parse_patch "controlplane" "$f")
    NODES+=("$entry")
    CP_IPS+=("$(node_ip "$entry")")
  done

  for f in $(ls patches/workers/*.yaml 2>/dev/null | sort); do
    NODES+=("$(parse_patch "worker" "$f")")
  done

  [[ ${#NODES[@]} -eq 0 ]] && die "No patch files found in patches/."
  [[ ${#CP_IPS[@]} -eq 0 ]] && die "No controlplane patches found."

  BOOTSTRAP_IP="${CP_IPS[0]}"
}

# ── Validation ────────────────────────────────────────────────────────────────
check_disk() {
  local ip=$1 disk=$2; shift 2
  disk="${disk#/dev/}"  # talosctl get disks reports bare names (sda, not /dev/sda)
  local output
  if ! output=$(talosctl get disks "$@" --nodes "$ip" 2>&1); then
    echo "    FAIL [$ip] cannot connect: $output"
    return 1
  fi
  if ! awk -v d="$disk" '{for(i=1;i<=NF;i++) if($i==d){f=1; exit}} END{exit !f}' <<< "$output"; then
    echo "    FAIL [$ip] disk $disk not found. Available:"
    awk 'NR>1 {print "      "$0}' <<< "$output"
    return 1
  fi
}

check_iface() {
  local ip=$1 iface=$2; shift 2
  local output
  if ! output=$(talosctl get links "$@" --nodes "$ip" 2>&1); then
    echo "    FAIL [$ip] cannot connect: $output"
    return 1
  fi
  if ! awk -v i="$iface" '{for(j=1;j<=NF;j++) if($j==i){f=1; exit}} END{exit !f}' <<< "$output"; then
    echo "    FAIL [$ip] interface $iface not found. Available:"
    awk 'NR>1 {print "      "$0}' <<< "$output"
    return 1
  fi
}

validate_all() {
  local mode=$1
  local errors=0 auth=()
  [[ "$mode" == "init" ]] && auth=("--insecure") || auth=("--talosconfig" "$TALOSCONFIG")

  echo "==> Validating nodes (${mode})..."
  for node in "${NODES[@]}"; do
    local name ip disk iface node_ok=true
    name=$(node_name "$node"); ip=$(node_ip "$node")
    disk=$(node_disk "$node"); iface=$(node_iface "$node")

    check_disk  "$ip" "$disk"  "${auth[@]}" || { node_ok=false; errors=$((errors+1)); }
    check_iface "$ip" "$iface" "${auth[@]}" || { node_ok=false; errors=$((errors+1)); }
    [[ "$node_ok" == true ]] && echo "    ok  $name ($ip)  disk=$disk  iface=$iface"
  done

  [[ $errors -gt 0 ]] && die "$errors check(s) failed — fix patches and retry."
  echo "==> All nodes validated."
}

# ── Config generation ─────────────────────────────────────────────────────────
gen_configs() {
  local tmp
  tmp=$(mktemp)
  trap "rm -f $tmp" RETURN

  sops --decrypt "$SECRETS_ENC" > "$tmp"
  talosctl gen config "$CLUSTER_NAME" "$CLUSTER_ENDPOINT" \
    --with-secrets "$tmp" \
    --force

  # gen config sets endpoint to VIP — unusable pre-bootstrap and for recovery.
  talosctl config endpoint "${CP_IPS[@]}" --talosconfig "$TALOSCONFIG"
}

# ── Patch + Validate ──────────────────────────────────────────────────────────
patch_all_nodes() {
  rm -rf generated && mkdir -p generated
  echo "==> Generating patched configs..."
  for node in "${NODES[@]}"; do
    local role name base
    role=$(node_role "$node"); name=$(node_name "$node")
    [[ "$role" == "controlplane" ]] && base="./controlplane.yaml" || base="./worker.yaml"
    talosctl machineconfig patch "$base" \
      --patch @./patches/all-nodes.yaml \
      --patch @"$(node_patch "$node")" \
      --output "./generated/${name}.yaml"
    echo "    generated/${name}.yaml"
  done
}

validate_configs() {
  echo "==> Validating generated configs..."
  for node in "${NODES[@]}"; do
    local name="$(node_name "$node")"
    talosctl validate --config "./generated/${name}.yaml" --mode metal
    echo "    ok  $name"
  done
}

# ── Apply ─────────────────────────────────────────────────────────────────────
apply_node() {
  local node=$1 mode=$2
  local name ip auth=()
  name=$(node_name "$node"); ip=$(node_ip "$node")
  [[ "$mode" == "init" ]] && auth=("--insecure") || auth=("--talosconfig" "$TALOSCONFIG")

  echo "    $name ($ip)"
  talosctl apply-config "${auth[@]}" \
    --nodes "$ip" \
    --file "./generated/${name}.yaml"
}

# ── Wait ──────────────────────────────────────────────────────────────────────
wait_kube_api() {
  echo -n "    waiting for Kubernetes API"
  local i=0
  until kubectl get nodes --kubeconfig=./kubeconfig > /dev/null 2>&1; do
    sleep 5; echo -n "."; i=$((i+1))
    [[ $i -ge 120 ]] && die "timeout waiting for Kubernetes API (10m)"
  done
  sleep 5
  echo " ready"
}

wait_etcd_preparing() {
  local ip=$1
  echo -n "    waiting for etcd Preparing on $ip"
  local i=0
  until talosctl -n "$ip" --talosconfig "$TALOSCONFIG" service etcd 2>/dev/null | grep -q "Preparing"; do
    sleep 5; echo -n "."; i=$((i+1))
    [[ $i -ge 84 ]] && die "timeout waiting for etcd Preparing on $ip (7m)"
  done
  sleep 5
  echo " ready"
}

# ── Init ──────────────────────────────────────────────────────────────────────
do_init() {
  [[ -f "$SECRETS_ENC" ]] && die "secrets.enc.yaml exists — already initialized. Use --apply."
  [[ -f ".sops.yaml" ]]   || die ".sops.yaml not found. See README: setup-sops."

  # On failure: wipe generated files so --init can be retried cleanly.
  # After nodes are configured, preserve secrets.enc.yaml + talosconfig — they're
  # the only credentials to reach a cluster that's already running.
  _init_applied=false
  _init_cleanup() {
    local rc=$?
    rm -f secrets.yaml "${SECRETS_ENC}.tmp"
    if [[ $rc -ne 0 ]]; then
      rm -f controlplane.yaml worker.yaml
      if [[ "$_init_applied" == false ]]; then
        rm -f "$SECRETS_ENC" talosconfig
        echo "==> Init failed (rc=$rc) — cleaned all generated files. Safe to retry --init." >&2
      else
        echo "==> Init failed (rc=$rc) after node config applied. secrets.enc.yaml + talosconfig preserved." >&2
        echo "==> Fix the issue and re-run --apply, or wipe nodes and retry --init." >&2
      fi
    fi
  }
  trap '_init_cleanup' EXIT

  echo "==> Generating secrets..."
  talosctl gen secrets -o secrets.yaml

  echo "==> Encrypting secrets (SOPS)..."
  sops --encrypt secrets.yaml > "${SECRETS_ENC}.tmp"
  mv "${SECRETS_ENC}.tmp" "$SECRETS_ENC"
  rm -f secrets.yaml

  echo "==> Generating base configs..."
  gen_configs
  patch_all_nodes
  validate_configs

  validate_all "init"

  echo "==> Applying config to all nodes..."
  for node in "${NODES[@]}"; do
    apply_node "$node" "init"
  done
  _init_applied=true

  echo "==> Waiting for bootstrap node etcd Preparing..."
  wait_etcd_preparing "$BOOTSTRAP_IP"

  echo "==> Bootstrapping etcd on $BOOTSTRAP_IP..."
  talosctl bootstrap --nodes "$BOOTSTRAP_IP" --talosconfig "$TALOSCONFIG"

  echo "==> Fetching kubeconfig..."
  local i=0
  until talosctl kubeconfig ./kubeconfig --nodes "$BOOTSTRAP_IP" --talosconfig "$TALOSCONFIG" 2>/dev/null; do
    sleep 5; i=$((i+1))
    [[ $i -ge 60 ]] && die "timeout fetching kubeconfig (5m)"
  done
  # kubeconfig server defaults to the VIP (10.0.0.10) on the private VLAN, which
  # this host can't route. Repoint at a CP public IP — valid because that IP is in
  # apiServer.certSANs (patches/all-nodes.yaml).
  kubectl config set-cluster "$CLUSTER_NAME" \
    --server="https://${BOOTSTRAP_IP}:6443" --kubeconfig=./kubeconfig
  export KUBECONFIG=./kubeconfig

  echo "==> Waiting for Kubernetes API..."
  wait_kube_api

  echo "==> Installing Gateway API CRDs..."
  local gw="https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd"
  kubectl apply -f "${gw}/standard/gateway.networking.k8s.io_gatewayclasses.yaml"
  kubectl apply -f "${gw}/standard/gateway.networking.k8s.io_gateways.yaml"
  kubectl apply -f "${gw}/standard/gateway.networking.k8s.io_httproutes.yaml"
  kubectl apply -f "${gw}/standard/gateway.networking.k8s.io_referencegrants.yaml"
  kubectl apply -f "${gw}/standard/gateway.networking.k8s.io_grpcroutes.yaml"
  kubectl apply -f "${gw}/experimental/gateway.networking.k8s.io_tlsroutes.yaml"

  echo "==> Installing Cilium ${CILIUM_VERSION}..."
  helm repo add cilium https://helm.cilium.io/ 2>/dev/null || true
  helm repo update cilium
  helm install cilium cilium/cilium \
    --version "$CILIUM_VERSION" \
    --namespace kube-system \
    --values "$CILIUM_VALUES"

  echo "==> Cluster health check..."
  talosctl health --nodes "$BOOTSTRAP_IP" --talosconfig "$TALOSCONFIG"

  echo ""
  echo "Done."
  echo "  kubeconfig:  ./kubeconfig"
  echo "  talosconfig: ./talosconfig"
  echo "  Next: git add secrets.enc.yaml && git commit"
}

# ── Apply (Day 2) ─────────────────────────────────────────────────────────────
do_apply() {
  [[ -f "$SECRETS_ENC" ]] || die "secrets.enc.yaml not found. Run --init first."
  [[ -f "$TALOSCONFIG" ]] || die "talosconfig not found. Run --init first."

  echo "==> Regenerating base configs from secrets..."
  gen_configs
  patch_all_nodes
  validate_configs

  validate_all "apply"

  echo "==> Applying config to control plane nodes (one at a time)..."
  for node in "${NODES[@]}"; do
    [[ "$(node_role "$node")" != "controlplane" ]] && continue
    local ip
    ip=$(node_ip "$node")
    apply_node "$node" "apply"
    echo "    sleeping 15s then checking node health..."
    sleep 15
    talosctl health --nodes "$ip" --talosconfig "$TALOSCONFIG" --wait-timeout 10m
  done

  echo "==> Applying config to worker nodes..."
  for node in "${NODES[@]}"; do
    [[ "$(node_role "$node")" != "worker" ]] && continue
    apply_node "$node" "apply"
  done

  echo "Done."
}

# ── Main ──────────────────────────────────────────────────────────────────────
cd "$(dirname "$0")/.."

command -v yq      >/dev/null || die "yq required:      brew install yq"
command -v sops    >/dev/null || die "sops required:    brew install sops"
command -v talosctl >/dev/null || die "talosctl required: brew install siderolabs/tap/talosctl"

load_nodes

case "${1:-}" in
  --init)  do_init ;;
  --apply) do_apply ;;
  *)
    echo "Usage: $0 [--init|--apply]"
    echo "  --init   First-time cluster setup"
    echo "  --apply  Day-2 config update"
    exit 1
    ;;
esac
