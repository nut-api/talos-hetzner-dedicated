# Testing Cilium Network Policy with Istio Ambient Mode: What Actually Works

*A hands-on guide to L4/L7 enforcement when ztunnel is in the picture*

---

When I set up Cilium alongside Istio ambient mode, I expected the official demo to "just work." It didn't — and the reason turned out to be more interesting than a typo. This post walks through what I actually tested, what broke, what worked, and the correct policy patterns to use when these two tools share a cluster.

**What you'll get from this:** a reproducible test suite for validating Cilium + Istio ambient networking, and a clear picture of which policy type to reach for at each layer.

**Prerequisites:** A Kubernetes cluster with Cilium (`cni.exclusive: false`, `socketLB.hostNamespaceOnly: true`) and Istio installed in ambient mode (ztunnel running as DaemonSet). `istioctl` available locally.

---

## The Setup

Three namespaces. Two in the ambient mesh, one outside.

```bash
kubectl create ns red && kubectl label ns red istio.io/dataplane-mode=ambient
kubectl create ns blue && kubectl label ns blue istio.io/dataplane-mode=ambient
kubectl create ns green   # no ambient label — plain pod networking
```

Deploy httpbin and netshoot in each namespace. Patch the httpbin Service to expose port 80 so curl works without specifying a port:

```bash
kubectl -n red apply -f https://raw.githubusercontent.com/cilium/cilium/HEAD/examples/kubernetes-istio/httpbin.yaml
kubectl -n red apply -f https://raw.githubusercontent.com/cilium/cilium/HEAD/examples/kubernetes-istio/netshoot.yaml
kubectl -n blue apply -f https://raw.githubusercontent.com/cilium/cilium/HEAD/examples/kubernetes-istio/httpbin.yaml
kubectl -n blue apply -f https://raw.githubusercontent.com/cilium/cilium/HEAD/examples/kubernetes-istio/netshoot.yaml
kubectl -n green apply -f https://raw.githubusercontent.com/cilium/cilium/HEAD/examples/kubernetes-istio/netshoot.yaml

# httpbin container listens on 8080, service default is 8000 — add port 80 for clean curl
kubectl patch svc -n red httpbin --type='json' \
  -p='[{"op":"add","path":"/spec/ports/-","value":{"name":"http80","port":80,"targetPort":8080,"protocol":"TCP"}}]'
kubectl patch svc -n blue httpbin --type='json' \
  -p='[{"op":"add","path":"/spec/ports/-","value":{"name":"http80","port":80,"targetPort":8080,"protocol":"TCP"}}]'

kubectl wait --for=condition=ready pod -n red --all --timeout=90s
kubectl wait --for=condition=ready pod -n blue --all --timeout=90s
kubectl wait --for=condition=ready pod -n green --all --timeout=90s
```

---

## Part 1: Baseline — Does Ambient Mode Work At All?

Before touching any policy, confirm all six client-server combinations reach the server.

```bash
for client in red blue green; do
  for server in red blue; do
    kubectl exec -n $client deploy/netshoot -- \
      curl http://httpbin.$server/ip -s -o /dev/null -m 5 \
      -w "client '$client' → server '$server': %{http_code}\n"
  done
done
```

Expected — and actual — output:

```
client 'red'   → server 'red':  200
client 'blue'  → server 'red':  200
client 'green' → server 'red':  200
client 'red'   → server 'blue': 200
client 'blue'  → server 'blue': 200
client 'green' → server 'blue': 200
```

All 200. Cilium and ztunnel coexist without conflict. Under the hood, ambient-mode pods communicate via HBONE — an mTLS tunnel that ztunnel opens on **port 15008**. You can see it in ztunnel's access logs:

```
src.workload="netshoot" src.namespace="red"
dst.addr=10.244.x.x:15008 dst.hbone_addr=10.244.x.x:80
direction="outbound"
```

That port number matters a lot for what comes next.

---

## Part 2: Cilium L4 Policy in Ambient Mode

Goal: let red and blue reach `httpbin` in the blue namespace, block green.

The critical detail: **Cilium enforces at the HBONE layer**, so it sees traffic arriving at the pod on port `15008`, not the application port. Use that port in your `CiliumNetworkPolicy`.

```yaml
# l4-policy-ambient.yaml
apiVersion: "cilium.io/v2"
kind: CiliumNetworkPolicy
metadata:
  name: "default"
  namespace: blue
specs:
  - endpointSelector:
      matchLabels:
        app: httpbin
    ingress:
    - fromEndpoints:
      - matchExpressions:
          - key: io.kubernetes.pod.namespace
            operator: In
            values:
            - red
            - blue
      toPorts:
      - ports:
        - port: "15008"   # HBONE port — not 80, not 8080
          protocol: TCP
```

```bash
kubectl apply -f l4-policy-ambient.yaml
sleep 3

kubectl exec -n red   deploy/netshoot -- curl http://httpbin.blue/ip -s -o /dev/null -m 5 -w "red→blue: %{http_code}\n"
kubectl exec -n blue  deploy/netshoot -- curl http://httpbin.blue/ip -s -o /dev/null -m 5 -w "blue→blue: %{http_code}\n"
kubectl exec -n green deploy/netshoot -- curl http://httpbin.blue/ip -s -o /dev/null -m 5 -w "green→blue: %{http_code}\n"
```

```
red→blue:   200  ✓
blue→blue:  200  ✓
green→blue: 000  ✓
```

Confirm the drop via Cilium monitor:

```bash
CILIUM_POD=$(kubectl get pod -n kube-system -l k8s-app=cilium \
  --field-selector spec.nodeName=$(kubectl get pod -n blue -l app=httpbin \
  -o jsonpath='{.items[0].spec.nodeName}') \
  -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n kube-system $CILIUM_POD -- cilium monitor --type drop
```

While firing a request from green you'll see:

```
drop (Policy denied) 10.244.x.x:port -> 10.244.x.x:15008 tcp SYN
```

---

## Part 3: Cilium L7 Policy in Ambient Mode — And Why It Fails

Add HTTP-level rules on top:

```yaml
toPorts:
- ports:
  - port: "15008"
    protocol: TCP
  rules:
    http:
    - method: "GET"
      path: "/ip"
```

```bash
kubectl exec -n red  deploy/netshoot -- curl http://httpbin.blue/ip -s -o /dev/null -m 5 -w "red→blue: %{http_code}\n"
kubectl exec -n blue deploy/netshoot -- curl http://httpbin.blue/ip -s -o /dev/null -m 5 -w "blue→blue: %{http_code}\n"
```

```
red→blue:  000
blue→blue: 000
```

Both allowed namespaces fail. HBONE is mTLS-encrypted. Cilium's Envoy proxy cannot inspect the HTTP method or path inside the tunnel. Any HTTP rule on port 15008 breaks all traffic.

**Cilium L7 policy is incompatible with Istio ambient mode** while ztunnel is in the path.

---

## Part 4: Cilium L7 Policy — Ambient OFF

Take ztunnel out of the picture and let Cilium handle everything directly.

```bash
kubectl label namespace red  istio.io/dataplane-mode-
kubectl label namespace blue istio.io/dataplane-mode-
```

Switch the policy to the container port:

```yaml
# l7-policy-no-ambient.yaml
apiVersion: "cilium.io/v2"
kind: CiliumNetworkPolicy
metadata:
  name: "default"
  namespace: blue
specs:
  - endpointSelector:
      matchLabels:
        app: httpbin
    ingress:
    - fromEndpoints:
      - matchExpressions:
          - key: io.kubernetes.pod.namespace
            operator: In
            values:
            - red
            - blue
      toPorts:
      - ports:
        - port: "8080"   # container port — what Cilium sees without HBONE
          protocol: TCP
        rules:
          http:
          - method: "GET"
            path: "/ip"
```

```bash
kubectl apply -f l7-policy-no-ambient.yaml
sleep 3

kubectl exec -n red   deploy/netshoot -- curl http://httpbin.blue/ip   -s -o /dev/null -m 5 -w "red→blue /ip: %{http_code}\n"
kubectl exec -n blue  deploy/netshoot -- curl http://httpbin.blue/ip   -s -o /dev/null -m 5 -w "blue→blue /ip: %{http_code}\n"
kubectl exec -n green deploy/netshoot -- curl http://httpbin.blue/ip   -s -o /dev/null -m 5 -w "green→blue /ip: %{http_code}\n"
kubectl exec -n red   deploy/netshoot -- curl http://httpbin.blue/deny -s -o /dev/null -m 5 -w "red→blue /deny: %{http_code}\n"
```

```
red→blue /ip:   200  ✓
blue→blue /ip:  200  ✓
green→blue /ip: 000  ✓
red→blue /deny: 403  ✓
```

Cilium L7 enforcement works correctly once ztunnel is no longer encrypting the traffic.

---

## Part 5: Istio AuthorizationPolicy in Ambient Mode — The Right Way

Re-enable ambient:

```bash
kubectl label namespace red  istio.io/dataplane-mode=ambient
kubectl label namespace blue istio.io/dataplane-mode=ambient
```

### Attempt 1: Single policy, no waypoint

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: httpbin-l7
  namespace: blue
spec:
  selector:
    matchLabels:
      app: httpbin
  action: ALLOW
  rules:
  - from:
    - source:
        namespaces: ["red", "blue"]
    to:
    - operation:
        methods: ["GET"]
        paths: ["/ip"]
```

```
red→blue /ip:  000
blue→blue /ip: 000
```

ztunnel receives the policy, sees L7 conditions it can't evaluate, and denies everything. Its log:

```
error="connection closed due to policy rejection: allow policies exist, but none allowed"
```

ztunnel is an L4 proxy. It handles namespace and principal. It does not inspect HTTP.

### Attempt 2: Waypoint proxy + two-layer policy (correct approach)

Deploy a waypoint — a full Envoy proxy that *can* evaluate L7 conditions:

```bash
istioctl waypoint apply --namespace blue --enroll-namespace
kubectl wait --for=condition=ready pod/$(kubectl get pod -n blue -l istio.io/waypoint \
  -o jsonpath='{.items[0].metadata.name}') -n blue --timeout=60s
```

Split into two policies. One for ztunnel (L4), one for the waypoint (L7):

**L4 — enforced by ztunnel** (selector only, no `targetRef`):

```yaml
# httpbin-l4.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: httpbin-l4
  namespace: blue
spec:
  selector:
    matchLabels:
      app: httpbin
  action: ALLOW
  rules:
  - from:
    - source:
        namespaces: ["red", "blue"]
```

**L7 — enforced by waypoint** (`targetRef: Gateway/waypoint`):

```yaml
# httpbin-l7.yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: httpbin-l7
  namespace: blue
spec:
  targetRefs:
  - kind: Gateway
    group: gateway.networking.k8s.io
    name: waypoint
  action: ALLOW
  rules:
  - from:
    - source:
        namespaces: ["red", "blue"]
    to:
    - operation:
        methods: ["GET"]
        paths: ["/ip"]
```

```bash
kubectl apply -f httpbin-l4.yaml
kubectl apply -f httpbin-l7.yaml
sleep 3

kubectl exec -n red   deploy/netshoot -- curl http://httpbin.blue/ip   -s -o /dev/null -m 5 -w "red→blue /ip: %{http_code}\n"
kubectl exec -n blue  deploy/netshoot -- curl http://httpbin.blue/ip   -s -o /dev/null -m 5 -w "blue→blue /ip: %{http_code}\n"
kubectl exec -n green deploy/netshoot -- curl http://httpbin.blue/ip   -s -o /dev/null -m 5 -w "green→blue /ip: %{http_code}\n"
kubectl exec -n red   deploy/netshoot -- curl http://httpbin.blue/deny -s -o /dev/null -m 5 -w "red→blue /deny: %{http_code}\n"
kubectl exec -n blue  deploy/netshoot -- curl http://httpbin.blue/deny -s -o /dev/null -m 5 -w "blue→blue /deny: %{http_code}\n"
```

```
red→blue /ip:   200  ✓
blue→blue /ip:  200  ✓
green→blue /ip: 000  ✓
red→blue /deny: 403  ✓
blue→blue /deny: 403  ✓
```

Same result as Cilium L7 without ambient — but now with mTLS on every hop and ztunnel enforcing identity at L4.

---

## The Mental Model

```
[source pod]
     │
     ▼
 [ztunnel]  ← AuthorizationPolicy (selector, L4 only: namespace/principal)
     │ HBONE/mTLS
     ▼
 [waypoint]  ← AuthorizationPolicy (targetRef: Gateway, L7: method/path)
     │ HBONE/mTLS
     ▼
[destination pod]
```

| Mode | Layer | Tool | Port in policy |
|------|-------|------|----------------|
| Ambient ON | L4 | `CiliumNetworkPolicy` | `15008` (HBONE) |
| Ambient ON | L7 | `CiliumNetworkPolicy` | ❌ not supported |
| Ambient ON | L4 | `AuthorizationPolicy` (no targetRef) | — (identity-based) |
| Ambient ON | L7 | `AuthorizationPolicy` (targetRef: Gateway) | — (requires waypoint) |
| Ambient OFF | L4/L7 | `CiliumNetworkPolicy` | container port (`8080`) |

---

## Cleanup

```bash
kubectl delete ns red blue green
```

---

## References

- [Cilium — Istio Integration](https://docs.cilium.io/en/latest/network/servicemesh/istio/)
- [Istio Ambient — L7 Features with Waypoint](https://istio.io/latest/docs/ambient/usage/l7-features/)
- [Istio — AuthorizationPolicy targetRef](https://istio.io/latest/docs/reference/config/security/authorization-policy/)
- [Cilium example manifests](https://github.com/cilium/cilium/tree/HEAD/examples/kubernetes-istio)
