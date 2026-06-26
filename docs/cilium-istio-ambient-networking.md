# Cilium + Istio Ambient Mode: Networking Behavior

Cluster: Talos Linux, 3 CP + 2 workers, Cilium CNI (netkit datapath, kube-proxy replacement), Istio ambient mode (ztunnel).

## Cluster Config

| Setting | Value |
|---------|-------|
| `cni.exclusive` | `false` |
| `socketLB.hostNamespaceOnly` | `true` |
| `bpf.datapathMode` | `netkit` |
| `kubeProxyReplacement` | `true` |
| Istio ztunnel `proxyMode` | `Shared` (inpod state manager) |

## How Traffic Flows

**Ambient mode ON (red/blue namespaces):**
- Pod outbound → ztunnel intercepts → HBONE tunnel (mTLS, port 15008) → destination ztunnel → pod
- Cilium sees traffic at pod level as `src_ip:port → pod_ip:15008`
- Source identity preserved through HBONE; Cilium and ztunnel both see original namespace/workload

**Ambient mode OFF (green namespace):**
- Direct pod-to-pod; Cilium handles routing normally
- No HBONE, no mTLS

**With waypoint proxy:**
- All traffic to enrolled namespace goes: source → ztunnel → waypoint → ztunnel → destination pod
- Source identity at waypoint = original caller identity (not waypoint identity)
- Source identity at destination ztunnel = waypoint identity

---

## Test Results

### Setup

```
red   namespace: ambient ON, httpbin + netshoot
blue  namespace: ambient ON, httpbin + netshoot
green namespace: ambient OFF, netshoot only

httpbin service: port 80 → container 8080
```

### 1. Baseline Connectivity

All 6 combinations — expected 200.

```
red   → red  /ip : 200 ✓
blue  → red  /ip : 200 ✓
green → red  /ip : 200 ✓
red   → blue /ip : 200 ✓
blue  → blue /ip : 200 ✓
green → blue /ip : 200 ✓
```

HBONE establishes correctly. Cilium + ztunnel coexist without conflict.

---

### 2. Cilium L4 Policy (CiliumNetworkPolicy)

Policy on `blue/httpbin`, allow namespace `red` + `blue` on port `15008` (HBONE port — what Cilium sees at pod level in ambient mode):

```yaml
toPorts:
- ports:
  - port: "15008"
    protocol: TCP
```

```
red   → blue /ip : 200 ✓  (allowed)
blue  → blue /ip : 200 ✓  (allowed)
green → blue /ip : 000 ✓  (blocked — Policy denied, confirmed via cilium monitor)
```

Cilium drop log:
```
drop (Policy denied) 10.244.1.x:port -> 10.244.1.y:15008 tcp SYN
```

**Key:** In ambient mode, `CiliumNetworkPolicy` port must be `15008` (HBONE), not the application port. Cilium enforces at the HBONE layer.

---

### 3. Cilium L7 Policy (CiliumNetworkPolicy) — Ambient ON

Adding HTTP rules to the L7 policy on port `15008`:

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

```
red   → blue /ip : 000 ✗  (expected 200)
blue  → blue /ip : 000 ✗  (expected 200)
green → blue /ip : 000 ✓  (blocked)
```

**Result: L7 rules on port 15008 break all traffic including allowed sources.**

Reason: HBONE is TLS-encrypted. Cilium's Envoy proxy cannot inspect HTTP inside the HBONE tunnel. L7 CiliumNetworkPolicy is incompatible with Istio ambient mode.

---

### 4. Cilium L7 Policy — Ambient OFF

Remove ambient labels from red and blue, change policy port to `8080` (container port — what Cilium sees without HBONE):

```yaml
toPorts:
- ports:
  - port: "8080"
    protocol: TCP
  rules:
    http:
    - method: "GET"
      path: "/ip"
```

```
red   → blue /ip   : 200 ✓  (allowed, GET /ip matches)
blue  → blue /ip   : 200 ✓  (allowed)
green → blue /ip   : 000 ✓  (blocked — no namespace match)
red   → blue /deny : 403 ✓  (allowed source, path not in policy → Cilium returns 403)
blue  → blue /deny : 403 ✓
```

Cilium L7 enforcement works correctly when ztunnel is not in the path.

---

### 5. Istio AuthorizationPolicy — Ambient ON, No Waypoint

Apply `AuthorizationPolicy` with L7 conditions (method/path) directly on `blue/httpbin`:

```yaml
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
red   → blue /ip   : 000 ✗
blue  → blue /ip   : 000 ✗
green → blue /ip   : 000 ✓
```

ztunnel log:
```
error="connection closed due to policy rejection: allow policies exist, but none allowed"
```

**Result: Fails.** ztunnel receives L7 policy but cannot evaluate HTTP method/path (L4-only proxy). With any ALLOW rule present, unmatched traffic is denied → everything blocked.

---

### 6. Istio AuthorizationPolicy — Ambient ON, With Waypoint

Deploy waypoint proxy for blue namespace:

```bash
istioctl waypoint apply --namespace blue --enroll-namespace
```

Split into two policies:

**Policy 1 — L4 (enforced by ztunnel):** `selector` only, no `targetRef`
```yaml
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

**Policy 2 — L7 (enforced by waypoint):** `targetRef: Gateway/waypoint`
```yaml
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

```
red   → blue /ip   : 200 ✓  (allowed at L4 by ztunnel, allowed at L7 by waypoint)
blue  → blue /ip   : 200 ✓
green → blue /ip   : 000 ✓  (blocked at L4 by ztunnel — namespace not in allowlist)
red   → blue /deny : 403 ✓  (allowed at L4, path not in waypoint policy → 403)
blue  → blue /deny : 403 ✓
```

---

## Policy Port Reference

| Mode | Layer | Policy Type | Port to use |
|------|-------|-------------|-------------|
| Ambient ON | L4 | `CiliumNetworkPolicy` | `15008` (HBONE) |
| Ambient ON | L7 | `CiliumNetworkPolicy` | Not supported (TLS blocks inspection) |
| Ambient OFF | L4 | `CiliumNetworkPolicy` | container port (e.g. `8080`) |
| Ambient OFF | L7 | `CiliumNetworkPolicy` | container port (e.g. `8080`) |
| Ambient ON | L4 | `AuthorizationPolicy` (no targetRef) | — (ztunnel, identity-based) |
| Ambient ON | L7 | `AuthorizationPolicy` (no targetRef) | Not supported (ztunnel can't evaluate L7) |
| Ambient ON | L7 | `AuthorizationPolicy` (targetRef: Gateway) | — (waypoint, requires waypoint deployed) |

## Policy Architecture for Ambient Mode L7

Single-policy approach fails. Correct pattern requires two policies:

```
[source pod]
     │
     ▼
[ztunnel] ── enforces: AuthorizationPolicy (selector, L4 only: namespace/principal)
     │
     ▼  HBONE
     │
[waypoint] ── enforces: AuthorizationPolicy (targetRef: Gateway, L7: method/path)
     │
     ▼  HBONE
     │
[ztunnel inbound]
     │
     ▼
[destination pod]
```

Single `AuthorizationPolicy` without `targetRef` targeting L7 conditions is received by ztunnel. ztunnel cannot evaluate L7 conditions and denies all traffic when any ALLOW rule exists.
