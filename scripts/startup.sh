#!/usr/bin/env bash
# Runs on EVERY boot of the VM (GCE startup-script). Idempotent: each step checks
# the current state first and only builds what is missing, so a reboot or a
# re-run never breaks or duplicates anything.
set -euo pipefail
exec >> /var/log/rag-startup.log 2>&1
echo "=== startup $(date -Is) ==="

MD="http://metadata.google.internal/computeMetadata/v1"
meta() { curl -sf -H "Metadata-Flavor: Google" "$MD/$1"; }

PROJECT_ID="$(meta instance/attributes/project-id)"
REPO_URL="$(meta instance/attributes/repo-url)"
DB_LV_SIZE="$(meta instance/attributes/db-lv-size)"

DISK=/dev/disk/by-id/google-data
VG=rag_vg
APP_DIR=/opt/rag

# ---------- 1. Packages and Docker ----------
if ! command -v docker >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg lvm2 git jq
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
  systemctl enable --now docker
fi
command -v lvs >/dev/null 2>&1 || { apt-get update -y; apt-get install -y lvm2; }
command -v jq  >/dev/null 2>&1 || { apt-get update -y; apt-get install -y jq git; }
# Apache Bench (ab) for tests/run_tests.sh
command -v ab  >/dev/null 2>&1 || { apt-get update -y; apt-get install -y apache2-utils; }

# ---------- 2. LVM: two logical volumes on the data disk ----------
# db     -> /data/db  (database files)
# models -> /models   (model weights)
# Part of the volume group is left free so LVM snapshots can be taken.
if ! pvs "$DISK" >/dev/null 2>&1; then
  pvcreate "$DISK"
fi
if ! vgs "$VG" >/dev/null 2>&1; then
  vgcreate "$VG" "$DISK"
fi
if ! lvs "$VG/db" >/dev/null 2>&1; then
  lvcreate -L "$DB_LV_SIZE" -n db "$VG"
fi
if ! lvs "$VG/models" >/dev/null 2>&1; then
  lvcreate -l 60%FREE -n models "$VG"
fi

# Format only if there is no filesystem yet (never wipe existing data).
for lv in db models; do
  if ! blkid "/dev/$VG/$lv" >/dev/null 2>&1; then
    mkfs.ext4 -L "rag_$lv" "/dev/$VG/$lv"
  fi
done

mkdir -p /data/db /models
# Persistent mounts across reboots; add each line only once.
grep -q "/dev/$VG/db " /etc/fstab     || echo "/dev/$VG/db /data/db ext4 defaults,nofail 0 2" >> /etc/fstab
grep -q "/dev/$VG/models " /etc/fstab || echo "/dev/$VG/models /models ext4 defaults,nofail 0 2" >> /etc/fstab
mountpoint -q /data/db || mount /data/db
mountpoint -q /models  || mount /models

# A fresh ext4 volume contains lost+found, which would make MariaDB think its
# data directory is not empty. So the database uses a subfolder of the volume.
mkdir -p /data/db/mariadb
chown 999:999 /data/db/mariadb   # uid of the mysql user inside the mariadb image

# Folder for the Ollama model weights (compose.ai.yml bind-mounts it and will not create it).
mkdir -p /models/ollama

# ---------- 3. Application code ----------
if [ ! -d "$APP_DIR/.git" ]; then
  git clone "$REPO_URL" "$APP_DIR"
else
  git -C "$APP_DIR" pull --ff-only || echo "pull failed, continuing with existing code"
fi
# The compose file lives in a subfolder of the repo; fall back to the repo root if it moves.
COMPOSE_DIR="$APP_DIR/florida-poly-dining"
[ -f "$COMPOSE_DIR/compose.yml" ] || COMPOSE_DIR="$APP_DIR"
cd "$COMPOSE_DIR"

# ---------- 4. Secrets from Secret Manager (never stored in git) ----------
TOKEN="$(meta instance/service-accounts/default/token | jq -r .access_token)"
fetch_secret() {
  curl -sf -H "Authorization: Bearer $TOKEN" \
    "https://secretmanager.googleapis.com/v1/projects/$PROJECT_ID/secrets/$1/versions/latest:access" \
    | jq -r .payload.data | base64 -d
}
mkdir -p secrets init
umask 077
fetch_secret dining-db-password   > secrets/db_password.txt
fetch_secret dining-root-password > secrets/root_password.txt
umask 022

# ---------- 5. Start containers (a no-op if they are already running) ----------
export DINING_DB_PATH=/data/db/mariadb
# Non-secret settings for compose.ai.yml (WEB_IMAGE, WEB_PORT, CHAT_MODEL) come from an optional
# deploy.env file kept in the repo next to compose.yml. Never put passwords in it.
if [ -f deploy.env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./deploy.env
  set +a
fi
COMPOSE_FILES=(-f compose.yml)
# The AI services live in their own file; include it when present.
if [ -f compose.ai.yml ]; then
  if [ -n "${WEB_IMAGE:-}" ]; then
    COMPOSE_FILES+=(-f compose.ai.yml)
  else
    # compose.ai.yml refuses to load without WEB_IMAGE, which would stop the database too.
    echo "WARNING: WEB_IMAGE not set (add it to deploy.env); starting the database only"
  fi
fi
# ---------- 5a. Stage the model weights on the /models volume (no manual pull) ----------
# The Ollama replicas sit on an internal-only network with no internet, so a temporary
# container on the normal network downloads the models into the shared folder. Models that
# are already there are skipped, so this is cheap on every later boot.
EMBED_MODEL="${EMBED_MODEL:-nomic-embed-text:v1.5}"
stage_models() {
  local image m
  image="$(grep -m1 -E '^[[:space:]]+image: ollama/ollama' compose.ai.yml | awk '{print $2}')"
  image="${image:-ollama/ollama:0.11.10}"
  docker rm -f ollama-stage >/dev/null 2>&1 || true
  docker run -d --name ollama-stage -v /models/ollama:/root/.ollama "$image" >/dev/null
  for _ in $(seq 1 30); do
    docker exec ollama-stage ollama list >/dev/null 2>&1 && break
    sleep 2
  done
  for m in "$EMBED_MODEL" "${CHAT_MODEL:-}"; do
    [ -n "$m" ] || continue
    if docker exec ollama-stage ollama show "$m" >/dev/null 2>&1; then
      echo "model $m already staged"
    else
      echo "pulling model $m"
      docker exec ollama-stage ollama pull "$m" || echo "WARNING: could not pull $m"
    fi
  done
  docker rm -f ollama-stage >/dev/null 2>&1 || true
}
if [ -f compose.ai.yml ]; then
  stage_models || echo "WARNING: model staging failed (see messages above)"
fi

# Build the web image from florida-poly-dining/web (cached, so a no-op when nothing changed).
if [[ " ${COMPOSE_FILES[*]} " == *" compose.ai.yml "* ]]; then
  docker compose "${COMPOSE_FILES[@]}" build web \
    || echo "WARNING: web image build failed (see messages above)"
fi

# Not fatal: on a first boot the models may not be pulled yet, so the inference health check
# can time out. The infrastructure above is already built; fix the cause and re-run the script.
docker compose "${COMPOSE_FILES[@]}" up -d --wait \
  || echo "WARNING: docker compose up did not finish cleanly (see messages above)"

# ---------- 5b. Load the embeddings into the database (no manual step) ----------
# scripts/embed.py embeds only the chunks that have no vector yet, so re-running it on every
# boot is safe and adds nothing once the database is full. It runs in a small container on
# the internal network, with pymysql baked into an image built here (the internal network
# has no internet, so a pip install inside it would fail).
ingest_embeddings() {
  local net
  net="$(docker network ls --filter name=dining_internal --format '{{.Name}}' | head -n1)"
  [ -n "$net" ] || { echo "no dining_internal network found, skipping ingestion"; return 0; }
  if ! docker image inspect rag-ingest:1 >/dev/null 2>&1; then
    docker build -q -t rag-ingest:1 - <<'DOCKERFILE'
FROM python:3.12.8-slim
RUN pip install --no-cache-dir pymysql==1.1.1
DOCKERFILE
  fi
  docker run --rm --network "$net" \
    -e DB_HOST=mariadb -e DB_PASSWORD_FILE=/run/secrets/dining_db_password \
    -e OLLAMA_URL=http://ollama:11434 \
    -v "$PWD/scripts/embed.py:/app/embed.py:ro" \
    -v "$PWD/secrets/db_password.txt:/run/secrets/dining_db_password:ro" \
    rag-ingest:1 python /app/embed.py --model "$EMBED_MODEL"
}
if [ "${#COMPOSE_FILES[@]}" -gt 2 ] && [ -f scripts/embed.py ]; then
  ingest_embeddings || echo "WARNING: embedding load did not finish (models missing or Ollama down); it retries on the next run"
fi

# ---------- 5c. Observability: Prometheus, Grafana, node-exporter (own compose project) ----------
# Separate project because compose.observability.yml joins the existing dining_internal network
# as an external network. Grafana listens on 127.0.0.1:3000 only (reach it through an IAP tunnel).
if [ -f compose.observability.yml ]; then
  obs_net="$(docker network ls --filter name=dining_internal --format '{{.Name}}' | head -n1)"
  if [ -n "$obs_net" ]; then
    DINING_NETWORK="$obs_net" docker compose -p rag-observability -f compose.observability.yml up -d \
      || echo "WARNING: observability stack did not start (see messages above)"
  else
    echo "no dining_internal network found, skipping observability"
  fi
fi

# ---------- 6. Web autoscaler (3 to 6 containers), kept running by systemd ----------
if [ -f "$APP_DIR/scripts/rag-autoscale.service" ] && [ -n "${WEB_IMAGE:-}" ]; then
  chmod +x "$APP_DIR/scripts/autoscale.sh"
  install -m 0644 "$APP_DIR/scripts/rag-autoscale.service" /etc/systemd/system/rag-autoscale.service
  systemctl daemon-reload
  systemctl enable --now rag-autoscale
else
  echo "autoscaler not installed (needs scripts/rag-autoscale.service and WEB_IMAGE in deploy.env)"
fi
echo "=== startup finished $(date -Is) ==="