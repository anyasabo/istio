#!/usr/bin/env bash
# Reproduces stat_prefix collision (istio/istio#60415)
# Requires: minikube, kubectl, internet access for image pulls
set -euo pipefail

ISTIO_VERSION="${ISTIO_VERSION:-1.30.0}"
DIR="$(cd "$(dirname "$0")" && pwd)"

info() { echo -e "\033[0;32m[INFO]\033[0m $*"; }

cleanup() { kill $(jobs -p) 2>/dev/null || true; }
trap cleanup EXIT

# --- Cluster ---
info "Starting minikube..."
minikube start --driver=docker --cpus=4 --memory=8192 --kubernetes-version=v1.32.0

# --- Istio ---
info "Installing Istio ${ISTIO_VERSION} (permissive mTLS)..."
if ! command -v istioctl &>/dev/null; then
    curl -sL https://istio.io/downloadIstio | ISTIO_VERSION="${ISTIO_VERSION}" sh -
    export PATH="$PWD/istio-${ISTIO_VERSION}/bin:$PATH"
fi
istioctl install --set profile=demo -y
kubectl wait --for=condition=available deployment/istiod -n istio-system --timeout=180s

# --- Workloads ---
info "Deploying workloads..."
kubectl label namespace default istio-injection=enabled --overwrite
kubectl apply -f "${DIR}/httpbin.yaml"
kubectl apply -f "${DIR}/clients.yaml"
kubectl apply -f "${DIR}/envoyfilter.yaml"

info "Waiting for pods..."
kubectl wait --for=condition=ready pod -l app=httpbin --timeout=180s
kubectl wait --for=condition=ready pod -l app=sleep --timeout=180s
kubectl wait --for=condition=ready pod -l app=plain --timeout=180s

HTTPBIN_POD=$(kubectl get pod -l app=httpbin -o jsonpath='{.items[0].metadata.name}')
SLEEP_POD=$(kubectl get pod -l app=sleep -o jsonpath='{.items[0].metadata.name}')
PLAIN_POD=$(kubectl get pod -l app=plain -o jsonpath='{.items[0].metadata.name}')

# --- Verify collision in config ---
info "Checking for stat_prefix collision..."
echo ""
kubectl exec "${HTTPBIN_POD}" -c istio-proxy -- curl -s localhost:15000/config_dump | \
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
                    has_ac = any('adaptive' in hf.get('name','') for hf in tc.get('http_filters', []))
                    print(f'  transport={transport:12s} stat_prefix={sp:30s} adaptive_concurrency={has_ac}')
"
echo ""

# --- Seed calibration ---
info "Seeding adaptive concurrency (100 requests per path, then 35s calibration wait)..."
kubectl exec "${SLEEP_POD}" -c sleep -- sh -c 'for i in $(seq 1 100); do curl -s http://httpbin:8000/get > /dev/null; done'
kubectl exec "${PLAIN_POD}" -c plain -- sh -c 'for i in $(seq 1 100); do curl -s http://httpbin:8000/get > /dev/null; done'
sleep 35

# --- Concurrent traffic + gauge observation ---
info "Sending concurrent mTLS + plaintext traffic and polling gauge..."
kubectl exec "${SLEEP_POD}" -c sleep -- \
    sh -c 'for i in $(seq 1 500); do curl -s http://httpbin:8000/delay/0.05 > /dev/null; done' &
kubectl exec "${PLAIN_POD}" -c plain -- \
    sh -c 'for i in $(seq 1 500); do curl -s http://httpbin:8000/delay/0.05 > /dev/null; done' &

echo ""
echo "  time     | concurrency_limit gauges"
echo "  ---------|-------------------------"
for i in $(seq 1 10); do
    sleep 4
    STATS=$(kubectl exec "${HTTPBIN_POD}" -c istio-proxy -- \
        curl -s localhost:15000/stats 2>/dev/null | \
        grep "gradient_controller.concurrency_limit:" || true)
    if [ -n "${STATS}" ]; then
        echo "  $(date +%H:%M:%S) | $(echo "${STATS}" | tr '\n' '  ')"
    fi
done

echo ""
info "Done."
echo ""
echo "If the bug is present, you'll see a SINGLE concurrency_limit gauge shared"
echo "between both the TLS and raw_buffer chains. Under concurrent traffic its"
echo "value is corrupted (jumps to max 1000 or flaps between unrelated values)."
echo ""
echo "After the fix (istio/istio#60416), you'll see TWO separate gauges:"
echo "  http.inbound_0.0.0.0_80;.adaptive_concurrency.gradient_controller.concurrency_limit"
echo "  http.inbound_0.0.0.0_80_plaintext;.adaptive_concurrency.gradient_controller.concurrency_limit"
