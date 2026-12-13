#!/usr/bin/env bash
# Renders every crd/ and overlays/local/ directory, plus the optional policies and
# backends, and validates the output against the Kubernetes schemas and the CRDs
# rendered here.
# Needs kubectl, helm, kubeconform and python3 with PyYAML.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
channel=$(bash dev/k3s-channel.sh)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/manifests"

failed=0
for dir in */crd */overlays/local cert-manager/acme opentelemetry/backends/*; do
  echo "Rendering $dir"
  if ! kubectl kustomize --enable-helm "$dir" >"$work/manifests/${dir//\//-}.yaml"; then
    echo "::error::$dir doesn't render"
    failed=1
  fi
done
((failed == 0)) || exit 1

python3 .github/scripts/crd_schemas.py "$work/schemas" "$work/manifests"/*.yaml

# No published schema covers CustomResourceDefinition itself.
kubeconform -strict -summary \
  -skip CustomResourceDefinition \
  -kubernetes-version "${channel#v}.0" \
  -schema-location default \
  -schema-location "$work/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  "$work/manifests"
