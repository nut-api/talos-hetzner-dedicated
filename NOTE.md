# Talos Cluster Setup

## 1. Generate config & bootstrap control plane

```bash
export CONTROL_PLANE_IP="10.1.20.51"

# Check disk name on node
talosctl get disks --insecure --nodes $CONTROL_PLANE_IP

export CLUSTER_NAME=talos-test
export DISK_NAME=sda

talosctl gen config $CLUSTER_NAME https://$CONTROL_PLANE_IP:6443 --install-disk /dev/$DISK_NAME
talosctl apply-config --insecure --nodes $CONTROL_PLANE_IP --file controlplane.yaml
talosctl bootstrap --nodes $CONTROL_PLANE_IP --talosconfig=./talosconfig
talosctl --nodes $CONTROL_PLANE_IP --talosconfig=./talosconfig health

talosctl kubeconfig alternative-kubeconfig --nodes $CONTROL_PLANE_IP --talosconfig=./talosconfig
export KUBECONFIG=./alternative-kubeconfig
```

## 2. Cilium without kube-proxy

Regenerate config with the patch (disables kube-proxy):

```bash
talosctl gen config $CLUSTER_NAME https://$CONTROL_PLANE_IP:6443 --config-patch @patch.yaml --force
talosctl apply-config --insecure --nodes $CONTROL_PLANE_IP --file controlplane.yaml
```

Install Gateway API CRDs (standard channel):

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd/standard/gateway.networking.k8s.io_gatewayclasses.yaml
kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd/standard/gateway.networking.k8s.io_gateways.yaml
kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd/standard/gateway.networking.k8s.io_httproutes.yaml
kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd/standard/gateway.networking.k8s.io_referencegrants.yaml
kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd/standard/gateway.networking.k8s.io_grpcroutes.yaml
```

Install TLSRoute CRD (experimental channel):

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.4.1/config/crd/experimental/gateway.networking.k8s.io_tlsroutes.yaml
```

Install Cilium:

```bash
helm install \
    cilium \
    cilium/cilium \
    --version 1.18.0 \
    --namespace kube-system \
    --set ipam.mode=kubernetes \
    --set kubeProxyReplacement=true \
    --set securityContext.capabilities.ciliumAgent="{CHOWN,KILL,NET_ADMIN,NET_RAW,IPC_LOCK,SYS_ADMIN,SYS_RESOURCE,DAC_OVERRIDE,FOWNER,SETGID,SETUID}" \
    --set securityContext.capabilities.cleanCiliumState="{NET_ADMIN,SYS_ADMIN,SYS_RESOURCE}" \
    --set cgroup.autoMount.enabled=false \
    --set cgroup.hostRoot=/sys/fs/cgroup \
    --set k8sServiceHost=localhost \
    --set k8sServicePort=7445 \
    --set gatewayAPI.enabled=true \
    --set gatewayAPI.enableAlpn=true \
    --set gatewayAPI.enableAppProtocol=true

talosctl --nodes $CONTROL_PLANE_IP --talosconfig=./talosconfig health
```

## 3. Add a node

Apply config to the new node. Each server can get its own config.
If it's a control plane node, make sure the control plane IP in `controlplane.yaml` is the LB IP.

```bash
talosctl apply-config --nodes 10.1.20.52 --file controlplane.yaml --insecure
talosctl --talosconfig=./talosconfig config endpoints $CONTROL_PLANE_IP 10.1.20.52
```
