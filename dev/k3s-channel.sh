#!/usr/bin/env bash
set -euo pipefail

plan="$(dirname "${BASH_SOURCE[0]}")/../k3s/overlays/local/plan.yaml"
channel=$(sed -nE 's#^  channel: https://update\.k3s\.io/v1-release/channels/(v[0-9]+\.[0-9]+)[[:space:]]*$#\1#p' "$plan")
if [[ ! $channel =~ ^v[0-9]+\.[0-9]+$ ]]; then
  echo "Expected one k3s minor channel in $plan." >&2
  exit 1
fi

printf '%s\n' "$channel"
