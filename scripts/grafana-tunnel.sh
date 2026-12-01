#!/usr/bin/env bash
# Open an IAP SSH tunnel from Cloud Shell to the Grafana container on rag-vm.
#
# Usage (in Cloud Shell, from the repo folder):  bash scripts/grafana-tunnel.sh
# Then click Cloud Shell's Web Preview button -> "Preview on port 8080",
# and open the dashboard "AI Infrastructure Observability".
# Keep this window open; press Ctrl-C to close the tunnel.
set -euo pipefail

VM="${VM:-rag-vm}"
ZONE="${ZONE:-us-central1-a}"
PORT="${PORT:-8080}"   # 8080 is the port Cloud Shell's default "Preview on port 8080" button uses

echo "Tunnel: Cloud Shell localhost:${PORT} -> ${VM} Grafana (port 3000)"
echo "Next: Web Preview -> Preview on port ${PORT}, then add /d/rag-observability/ai-infrastructure-observability to the address"
echo "Keep this window open. Ctrl-C closes the tunnel."
# Bind and connect on IPv4 explicitly: "localhost" can resolve to IPv6 (::1) in Cloud Shell,
# which fails with "bind: Cannot assign requested address".
exec gcloud compute ssh "${VM}" --zone "${ZONE}" --tunnel-through-iap -- \
  -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -L "127.0.0.1:${PORT}:127.0.0.1:3000"
