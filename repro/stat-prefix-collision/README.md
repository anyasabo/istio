# Reproducing stat_prefix collision (#60415)

Under permissive mTLS, Istiod generates both a TLS and a `raw_buffer` filter chain
for every inbound port with **the same `stat_prefix`**. Envoy interns stats by prefix,
so filters using per-chain gauges (like adaptive concurrency's `concurrency_limit`)
have their state overwritten by the other chain on every flush cycle.

## Quick start

```bash
./repro.sh
```

Requires: `minikube`, `kubectl`, `python3`, internet access for image pulls.

## What happens

1. Installs Istio 1.30.0 with permissive mTLS (default `demo` profile)
2. Deploys httpbin with the adaptive concurrency filter enabled
3. Deploys two clients: one in-mesh (mTLS) and one without a sidecar (plaintext)
4. Shows both filter chains share the same `stat_prefix`:
   ```
   transport=tls          stat_prefix=inbound_0.0.0.0_80;   adaptive_concurrency=True
   transport=raw_buffer   stat_prefix=inbound_0.0.0.0_80;   adaptive_concurrency=True
   ```
5. Sends concurrent traffic through both paths and polls the gauge

## What to look for

**Bug present (one shared gauge, corrupted):**
```
http.inbound_0.0.0.0_80;.adaptive_concurrency.gradient_controller.concurrency_limit: 1000
```

The value jumps erratically (76 → 1000 → 3 → 1000) as two independent filter
instances overwrite each other. The `1000` is the max cap being hit because the
collision prevents proper calibration.

**After fix (two gauges, each stable):**
```
http.inbound_0.0.0.0_80;.adaptive_concurrency.gradient_controller.concurrency_limit: 76
http.inbound_0.0.0.0_80_plaintext;.adaptive_concurrency.gradient_controller.concurrency_limit: 42
```

## Why this is hard to notice

1. **Counters are unaffected** — most dashboards use counters (request_count, errors),
   which are additive and accumulate correctly from either chain
2. **Stats are filtered by default** — Istio's `stats_matcher` excludes `http.*` stats,
   so the gauge is invisible without `proxyStatsMatcher` annotation
3. **Strict mTLS masks it** — only TLS chains exist in strict mode, so no collision
4. **Gauge flapping resembles load-driven adaptation** — looks like normal behavior

## Manual steps

If you prefer to run step-by-step instead of the script:

```bash
# 1. Start cluster
minikube start --driver=docker --cpus=4 --memory=8192 --kubernetes-version=v1.32.0

# 2. Install Istio
istioctl install --set profile=demo -y
kubectl label namespace default istio-injection=enabled --overwrite

# 3. Deploy
kubectl apply -f httpbin.yaml -f clients.yaml -f envoyfilter.yaml
kubectl wait --for=condition=ready pod -l app=httpbin --timeout=180s
kubectl wait --for=condition=ready pod -l app=sleep --timeout=180s
kubectl wait --for=condition=ready pod -l app=plain --timeout=180s

# 4. Verify collision
HTTPBIN=$(kubectl get pod -l app=httpbin -o jsonpath='{.items[0].metadata.name}')
kubectl exec $HTTPBIN -c istio-proxy -- curl -s localhost:15000/config_dump | \
    python3 -c "
import json, sys
data = json.load(sys.stdin)
for config in data.get('configs', []):
    for ls in config.get('dynamic_listeners', []):
        listener = ls.get('active_state', {}).get('listener', {})
        for fc in listener.get('filter_chains', []):
            match = fc.get('filter_chain_match', {})
            transport = match.get('transport_protocol', 'unset')
            for f in fc.get('filters', []):
                tc = f.get('typed_config', {})
                sp = tc.get('stat_prefix', '')
                if 'inbound_0' in sp:
                    print(f'{transport:12s} → {sp}')
"

# 5. Seed calibration (50 requests needed for min-RTT, 30s interval)
SLEEP=$(kubectl get pod -l app=sleep -o jsonpath='{.items[0].metadata.name}')
PLAIN=$(kubectl get pod -l app=plain -o jsonpath='{.items[0].metadata.name}')
kubectl exec $SLEEP -c sleep -- sh -c 'for i in $(seq 1 100); do curl -s http://httpbin:8000/get > /dev/null; done'
kubectl exec $PLAIN -c plain -- sh -c 'for i in $(seq 1 100); do curl -s http://httpbin:8000/get > /dev/null; done'
sleep 35

# 6. Observe collision under concurrent traffic
kubectl exec $SLEEP -c sleep -- sh -c 'while true; do curl -s http://httpbin:8000/delay/0.05 > /dev/null; done' &
kubectl exec $PLAIN -c plain -- sh -c 'while true; do curl -s http://httpbin:8000/delay/0.05 > /dev/null; done' &
watch -n 3 "kubectl exec $HTTPBIN -c istio-proxy -- curl -s localhost:15000/stats | grep concurrency_limit:"
```

## Cleanup

```bash
kubectl delete -f httpbin.yaml -f clients.yaml -f envoyfilter.yaml
istioctl uninstall --purge -y
minikube delete
```
