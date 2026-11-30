#!/usr/bin/env bash
# Out-of-memory demonstration for the inference container (owner: D; spec: Resource Management).
#
# Shows what happens when an Ollama container's memory limit is too small for the model, with
# evidence from docker inspect, dmesg and journalctl, and then shows the fix (the real limit).
#
# It starts ONE temporary container, "ollama-oomtest", from the same image and model folder as
# the production replicas. It never touches the running replicas, web, nginx or the database.
#
# Run ON THE VM, with sudo (dmesg and the docker socket need it):
#   sudo bash scripts/oom_demo.sh            # asks for confirmation
#   sudo bash scripts/oom_demo.sh --yes      # no prompt
# Optional settings (environment variables):
#   BAD_LIMITS   limits to try, smallest-needed first   (default "384m 256m 128m")
#   FIX_LIMIT    the working limit used in compose.ai.yml (default 4g)
#   MODEL        chat model                              (default CHAT_MODEL from deploy.env)
#
# PASS CRITERIA
#   1. With a too-small limit the container is OOM-killed: docker inspect shows OOMKilled=true
#      (or the kernel log shows a new "Memory cgroup out of memory" line) and the answer fails.
#   2. With the fix limit the same prompt succeeds, OOMKilled=false, and the peak memory is
#      printed (use it to size the limit; see docs/memory-sizing.md).
# Exit code: 0 both criteria pass, 1 otherwise.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_DIR="$REPO_DIR/florida-poly-dining"
RESULTS_DIR="${RESULTS_DIR:-$REPO_DIR/tests/results}"
NAME=ollama-oomtest
PROMPT="Say hello in five words."

BAD_LIMITS="${BAD_LIMITS:-384m 256m 128m}"
FIX_LIMIT="${FIX_LIMIT:-4g}"

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo bash scripts/oom_demo.sh"; exit 2; }
command -v docker >/dev/null || { echo "docker not found"; exit 2; }

IMAGE="$(grep -m1 -E '^[[:space:]]+image: ollama/ollama' "$COMPOSE_DIR/compose.ai.yml" 2>/dev/null | awk '{print $2}')"
IMAGE="${IMAGE:-ollama/ollama:0.11.10}"
MODEL="${MODEL:-$(grep -E '^CHAT_MODEL=' "$COMPOSE_DIR/deploy.env" 2>/dev/null | cut -d= -f2)}"
MODEL="${MODEL:-qwen2.5:1.5b-instruct}"

mkdir -p "$RESULTS_DIR"
LOG="$RESULTS_DIR/oom-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

say() { echo "$*"; }
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

say "=== OOM demonstration $(date -Is) ==="
say "image: $IMAGE   model: $MODEL   fix limit: $FIX_LIMIT   too-small limits to try: $BAD_LIMITS"
say "commit: $(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
say "VM memory: $(free -h | awk '/^Mem:/ {print "total " $2 ", available " $7}')"

if [ "${1:-}" != "--yes" ]; then
  read -r -p "Start a temporary '$NAME' container and let the kernel kill it? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { say "cancelled"; exit 2; }
fi

if [ ! -d /models/ollama ]; then
  say "FAIL: /models/ollama not found (is the models volume mounted?)"; exit 1
fi

oom_lines() { dmesg 2>/dev/null | grep -ci "out of memory"; }

# run_case LIMIT -> sets CASE_RC (exit status of the prompt), CASE_OOM (OOMKilled), CASE_STATE,
# CASE_EXIT, CASE_NEW_DMESG, CASE_OUT
run_case() {
  local limit="$1" before
  cleanup
  before="$(oom_lines)"
  docker run -d --name "$NAME" --memory "$limit" --memory-swap "$limit" --cpus 2 \
    -e OLLAMA_CONTEXT_LENGTH=2048 -e OLLAMA_NUM_PARALLEL=1 \
    -v /models/ollama:/root/.ollama "$IMAGE" >/dev/null
  for _ in $(seq 1 30); do
    docker exec "$NAME" ollama list >/dev/null 2>&1 && break
    sleep 1
  done
  say "\$ docker exec $NAME ollama run $MODEL \"$PROMPT\"     (memory limit $limit, swap disabled)"
  CASE_OUT="$(timeout 240 docker exec "$NAME" ollama run "$MODEL" "$PROMPT" 2>&1)"
  CASE_RC=$?
  sleep 3
  CASE_OOM="$(docker inspect -f '{{.State.OOMKilled}}' "$NAME" 2>/dev/null || echo unknown)"
  CASE_STATE="$(docker inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null || echo gone)"
  CASE_EXIT="$(docker inspect -f '{{.State.ExitCode}}' "$NAME" 2>/dev/null || echo '?')"
  CASE_NEW_DMESG=$(( $(oom_lines) - before ))
  say "prompt result: exit=$CASE_RC output: $(echo "$CASE_OUT" | tr '\n' ' ' | cut -c1-200)"
}

say ""
say "##### PART 1: memory limit too small for the model #####"
BAD_OK=0
BAD_USED=""
for L in $BAD_LIMITS; do
  run_case "$L"
  say "docker inspect: OOMKilled=$CASE_OOM  Status=$CASE_STATE  ExitCode=$CASE_EXIT   new kernel OOM lines=$CASE_NEW_DMESG"
  if [ "$CASE_OOM" = "true" ] || [ "$CASE_NEW_DMESG" -gt 0 ]; then
    BAD_OK=1; BAD_USED="$L"
    say "--- evidence: dmesg"
    dmesg -T 2>/dev/null | grep -iE "memory cgroup out of memory|out of memory: kill|killed process" | tail -n 5
    say "--- evidence: journalctl -k"
    journalctl -k --no-pager -n 400 2>/dev/null | grep -iE "memory cgroup out of memory|out of memory: kill|killed process" | tail -n 5
    break
  fi
  say "not killed at $L (the model may be memory-mapped and reclaimable); trying a smaller limit"
done
if [ "$BAD_OK" -eq 1 ]; then
  say "[PASS] with limit $BAD_USED the container hit the memory limit and the kernel OOM-killed it"
else
  say "[FAIL] no OOM kill observed at any of: $BAD_LIMITS (try a smaller BAD_LIMITS, e.g. BAD_LIMITS=\"96m\")"
fi

say ""
say "##### PART 2: the fix (limit $FIX_LIMIT, the value in compose.ai.yml) #####"
run_case "$FIX_LIMIT"
ID="$(docker inspect -f '{{.Id}}' "$NAME" 2>/dev/null || true)"
PEAK=""
for f in "/sys/fs/cgroup/system.slice/docker-$ID.scope/memory.peak" "/sys/fs/cgroup/docker/$ID/memory.max_usage_in_bytes"; do
  [ -r "$f" ] && PEAK="$(cat "$f")" && break
done
if [ -n "$PEAK" ]; then
  say "peak memory of the container (cgroup): $((PEAK / 1024 / 1024)) MiB of $FIX_LIMIT"
fi
say "--- docker stats (current usage)"
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.CPUPerc}}' "$NAME" 2>/dev/null
if [ "$CASE_RC" -eq 0 ] && [ -n "$CASE_OUT" ] && [ "$CASE_OOM" = "false" ]; then
  say "[PASS] with limit $FIX_LIMIT the same prompt succeeded and OOMKilled=false"
  FIX_OK=1
else
  say "[FAIL] the prompt did not succeed with limit $FIX_LIMIT (exit=$CASE_RC OOMKilled=$CASE_OOM)"
  FIX_OK=0
fi

cleanup
say ""
say "--- production replicas were not touched:"
docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'ollama|NAMES'

if [ "$BAD_OK" -eq 1 ] && [ "$FIX_OK" -eq 1 ]; then
  say "=== summary: PASS (log: $LOG) ==="; exit 0
fi
say "=== summary: FAIL (log: $LOG) ==="; exit 1