#!/usr/bin/env bash
# Deploys local overlays in dependency order.
set -euo pipefail

local_vm=false
case "$#:${1:-}" in
0:)
  vm_kubeconfig=/etc/rancher/k3s/k3s.yaml
  # This DNS config is installed by the VM's cloud-init.
  if [[ ! -f /etc/local-dns/dnsmasq.conf || ! -r $vm_kubeconfig || ${KUBECONFIG:-$vm_kubeconfig} != "$vm_kubeconfig" ]]; then
    echo 'Pass the target cluster explicitly: dev/bootstrap.sh --kubeconfig <file>' >&2
    exit 1
  fi
  KUBECONFIG=$vm_kubeconfig
  local_vm=true
  ;;
2:--kubeconfig)
  [[ -f $2 && -r $2 ]] || { echo "Can't read kubeconfig '$2'." >&2; exit 1; }
  KUBECONFIG=$(realpath -- "$2")
  ;;
*)
  echo 'Usage: dev/bootstrap.sh [--kubeconfig <file>]' >&2
  exit 1
  ;;
esac
export KUBECONFIG

cd "$(dirname "${BASH_SOURCE[0]}")/.."

for tool in kubectl helm; do
  command -v "$tool" >/dev/null || { echo "$tool is not installed or not on PATH." >&2; exit 1; }
done

step() { printf '\033[36m==> %s\033[0m\n' "$*"; }

# Server-side apply avoids the annotation size limit on large CRDs.
# Retry because admission webhooks may start after their deployments become Available.
deploy() {
  local manifest attempt applied crds
  manifest=$(mktemp)
  kubectl kustomize "$@" >"$manifest"
  for attempt in 1 2 3 4 5 6; do
    if applied=$(kubectl apply --server-side --force-conflicts -o name -f "$manifest"); then
      rm -f "$manifest"
      printf '%s\n' "$applied"
      mapfile -t crds < <(grep '^customresourcedefinition' <<<"$applied" || true)
      if ((${#crds[@]})); then
        kubectl wait --for=condition=Established --timeout=60s "${crds[@]}"
      fi
      return
    fi
    echo "Attempt $attempt: not everything applied (webhooks still starting); retrying in 10s." >&2
    sleep 10
  done
  rm -f "$manifest"
  echo "Applying $1 failed." >&2
  return 1
}

server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
step "Deploying to $server ($KUBECONFIG)"

if [[ $local_vm == true ]]; then
  bundled_chart=$(kubectl -n kube-system get helmcharts.helm.cattle.io gateway-api-crd --ignore-not-found -o name)
  if [[ -n $bundled_chart ]]; then
    echo 'The bundled k3s Gateway API chart is installed. See Gateway API under Updating in dev/README.md.' >&2
    exit 1
  fi
  # Older VMs need this on disk before the upgrade plan can restart k3s.
  drop_in=/etc/rancher/k3s/config.yaml.d/90-msa-gateway-api.yaml
  setting='disable+: [gateway-api-crd]'
  if ! grep -Fxq '  - gateway-api-crd' /etc/rancher/k3s/config.yaml &&
     ! grep -Fxq "$setting" "$drop_in" 2>/dev/null; then
    sudo install -d "$(dirname "$drop_in")"
    printf '%s\n' "$setting" | sudo tee "$drop_in" >/dev/null
  fi
fi

step 'k3s: system-upgrade-controller and upgrade plan'
deploy k3s/crd
deploy k3s/overlays/local
kubectl -n system-upgrade rollout status deployment/system-upgrade-controller --timeout=300s

# Before rabbitmq/crd: the topology operator's webhook certificate comes from cert-manager.
step 'cert-manager'
deploy cert-manager/crd
deploy cert-manager/overlays/local
kubectl -n cert-manager wait --for=condition=Available deployment --all --timeout=300s

step 'sealed-secrets'
deploy sealed-secrets/overlays/local

step 'reloader'
deploy reloader/overlays/local

step 'RabbitMQ operators'
deploy rabbitmq/crd
kubectl -n rabbitmq-system wait --for=condition=Available deployment --all --timeout=300s

step 'Istio'
deploy istio/crd --enable-helm
deploy istio/overlays/local --enable-helm
kubectl -n istio-system wait --for=condition=Available deployment/istiod --timeout=300s
kubectl -n istio-ingress wait --for=condition=Ready certificate/gateway-tls --timeout=120s
kubectl -n istio-ingress wait --for=condition=Programmed gateway/gateway --timeout=300s

step 'RabbitMQ'
deploy rabbitmq/overlays/local
kubectl -n rabbitmq-system wait --for=condition=AllReplicasReady rabbitmqcluster/rabbitmq --timeout=600s

step 'OpenTelemetry Collector'
deploy opentelemetry/overlays/local
kubectl -n observability rollout status deployment/otel-collector --timeout=300s

step 'Registry'
deploy registry/overlays/local
kubectl -n registry rollout status statefulset/registry --timeout=300s

step 'Waiting for sealed-secrets and reloader'
kubectl -n kube-system rollout status deployment/sealed-secrets-controller --timeout=300s
kubectl -n reloader-system wait --for=condition=Available deployment --all --timeout=300s

step 'Done'
