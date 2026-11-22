#!/usr/bin/env bash
# Deploys every component's local overlay onto the current kubectl context, in
# dependency order, waiting for each layer before the next. Safe to re-run.
#
# vm.sh / vm.ps1 copy the repository into the VM and run this there. It also
# works from any machine with kubectl and helm: KUBECONFIG=... dev/bootstrap.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Inside the k3s VM, use the node's own kubeconfig.
if [[ -z ${KUBECONFIG:-} && -r /etc/rancher/k3s/k3s.yaml ]]; then
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

for tool in kubectl helm; do
  command -v "$tool" >/dev/null || { echo "$tool is not installed or not on PATH." >&2; exit 1; }
done

step() { printf '\033[36m==> %s\033[0m\n' "$*"; }

# Renders a kustomization and applies it. Server-side, because some CRDs are too
# large for client-side apply's last-applied annotation. Waits for the CRDs it
# applied, so the next step can use them. An admission webhook can still be
# starting after its deployment is Available, so a failed pass is retried.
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

step "Deploying to context $(kubectl config current-context)"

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
