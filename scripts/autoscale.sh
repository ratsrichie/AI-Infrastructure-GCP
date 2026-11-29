#!/usr/bin/env bash
# Web-tier autoscaler (owner: C). Keeps 3 to 6 web containers, based on average CPU use.
#
# How it decides: every INTERVAL seconds it reads CPU from `docker stats` for all web
# containers and converts it to a percentage of each container's CPU limit (compose.ai.yml
# gives web 0.5 CPU, so 25% in `docker stats` = 50% of its limit).
#   - UP_CHECKS readings in a row above UP_PCT   -> add STEP_UP containers (max 6)
#   - DOWN_CHECKS readings in a row below DOWN_PCT -> remove 1 container (min 3)
# Scale-up is quick and scale-down is slow on purpose, so a load test is never hit by
# containers disappearing mid-run. COOLDOWN seconds pass between changes.
# Nginx re-resolves the 'web' name every 5 seconds, so new containers get traffic without
# a reload.
#
# Usage:   scripts/autoscale.sh            run forever (use sudo; needs the docker socket)
#          scripts/autoscale.sh --dry-run  log decisions but never change anything
# Install: see scripts/rag-autoscale.service (B can enable it from startup.sh).
#
# Every setting can be overridden with an environment variable (defaults below).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="${PROJECT_DIR:-$SCRIPT_DIR/../florida-poly-dining}"
PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"
PROJECT_NAME="${PROJECT_NAME:-$(basename "$PROJECT_DIR" | tr '[:upper:]' '[:lower:]')}"

MIN_WEB="${MIN_WEB:-3}"
MAX_WEB="${MAX_WEB:-6}"
WEB_CPU_LIMIT="${WEB_CPU_LIMIT:-0.5}"   # must match 'cpus:' of the web service
UP_PCT="${UP_PCT:-70}"
DOWN_PCT="${DOWN_PCT:-25}"
UP_CHECKS="${UP_CHECKS:-2}"
DOWN_CHECKS="${DOWN_CHECKS:-36}"        # 36 x 5 s = 3 minutes of low load
STEP_UP="${STEP_UP:-2}"
INTERVAL="${INTERVAL:-5}"
COOLDOWN="${COOLDOWN:-20}"
LOG="${LOG:-/var/log/rag-autoscale.log}"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

log() {
  local line
  line="$(date -Is) $*"
  echo "$line"
  echo "$line" >> "$LOG" 2>/dev/null || true
}

web_ids() {
  docker ps -q \
    --filter "label=com.docker.compose.project=$PROJECT_NAME" \
    --filter "label=com.docker.compose.service=web"
}

# Average CPU of all web containers as a percentage of their limit (integer).
avg_cpu_pct() {
  local ids
  ids="$(web_ids)"
  [ -z "$ids" ] && { echo 0; return; }
  # shellcheck disable=SC2086
  docker stats --no-stream --format '{{.CPUPerc}}' $ids 2>/dev/null \
    | tr -d '%' \
    | awk -v lim="$WEB_CPU_LIMIT" '{s+=$1; n++} END {if (n==0) print 0; else printf "%d\n", (s/n)/lim}'
}

scale_to() {
  local n="$1" image
  # compose.ai.yml requires WEB_IMAGE; if it is not exported, reuse the image the running
  # web containers already use.
  image="${WEB_IMAGE:-}"
  if [ -z "$image" ]; then
    image="$(docker inspect -f '{{.Config.Image}}' "$(web_ids | head -n1)" 2>/dev/null || true)"
  fi
  if [ -z "$image" ]; then
    log "ERROR cannot determine WEB_IMAGE; export it or start the web containers first"
    return 1
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    log "DRY-RUN would scale web to $n"
    return 0
  fi
  (
    cd "$PROJECT_DIR" || exit 1
    WEB_IMAGE="$image" docker compose -f compose.yml -f compose.ai.yml \
      up -d --no-deps --no-recreate --scale web="$n" web
  ) >> "$LOG" 2>&1
}

trap 'log "autoscaler stopped"; exit 0' INT TERM

log "autoscaler started: project=$PROJECT_NAME min=$MIN_WEB max=$MAX_WEB up>${UP_PCT}% x${UP_CHECKS} down<${DOWN_PCT}% x${DOWN_CHECKS} step_up=$STEP_UP dry_run=$DRY_RUN"

high=0
low=0
last_change=0

while true; do
  current="$(web_ids | wc -l | tr -d ' ')"
  pct="$(avg_cpu_pct)"
  now="$(date +%s)"

  if [ "$pct" -ge "$UP_PCT" ]; then high=$((high + 1)); low=0
  elif [ "$pct" -le "$DOWN_PCT" ]; then low=$((low + 1)); high=0
  else high=0; low=0
  fi

  log "web=$current cpu=${pct}% of limit (high=$high low=$low)"

  # Never leave the minimum: restore it if a container died or someone scaled it down.
  if [ "$current" -lt "$MIN_WEB" ]; then
    log "below minimum ($current < $MIN_WEB): scaling to $MIN_WEB"
    scale_to "$MIN_WEB" && last_change="$now"
  elif [ $((now - last_change)) -ge "$COOLDOWN" ]; then
    if [ "$high" -ge "$UP_CHECKS" ] && [ "$current" -lt "$MAX_WEB" ]; then
      target=$((current + STEP_UP)); [ "$target" -gt "$MAX_WEB" ] && target="$MAX_WEB"
      log "SCALE UP $current -> $target (cpu ${pct}%)"
      scale_to "$target" && { last_change="$now"; high=0; }
    elif [ "$low" -ge "$DOWN_CHECKS" ] && [ "$current" -gt "$MIN_WEB" ]; then
      target=$((current - 1))
      log "SCALE DOWN $current -> $target (cpu ${pct}%)"
      scale_to "$target" && { last_change="$now"; low=0; }
    fi
  fi

  sleep "$INTERVAL"
done