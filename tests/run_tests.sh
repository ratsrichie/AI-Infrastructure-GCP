#!/usr/bin/env bash
# Tests owned by C: smoke, front-end load (ab), rate limit. Logs go to tests/results/.
#
# Run ON THE VM (it needs docker), with sudo:
#   sudo ASK_BODY='{"question":"..."}' EXPECT_FACT='...' bash tests/run_tests.sh all
#   sudo bash tests/run_tests.sh smoke | load | ratelimit
#
# Settings (environment variables):
#   BASE_URL       default http://localhost   (use the VM's own address when run on the VM)
#   ASK_PATH       default /api/ask           the rate-limited AI endpoint (match nginx.conf)
#   ASK_BODY       JSON body for one AI question (CHANGE to match the app's real API)
#   EXPECT_FACT    text the answer to ASK_BODY must contain (a fact you know is in the data)
#   SOURCE_REGEX   how a cited source looks in the response (extended regex)
#   AB_REQUESTS / AB_CONCURRENCY   default 5000 / 50
#   BURST          requests fired at once in the rate-limit test (default 40)
#   MAX_WEB        container count the load test must reach (default 6)
#
# A check prints PASS, FAIL or SKIP. SKIP means "not configured", which is NOT a pass.
# Exit code: 0 all pass, 1 any FAIL, 2 no FAIL but at least one SKIP.
# The external-proof port test is separate: run tests/check_ports.sh from Cloud Shell.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_DIR="${PROJECT_DIR:-$REPO_DIR/florida-poly-dining}"
PROJECT_NAME="${PROJECT_NAME:-$(basename "$PROJECT_DIR" | tr '[:upper:]' '[:lower:]')}"
RESULTS_DIR="${RESULTS_DIR:-$SCRIPT_DIR/results}"

BASE_URL="${BASE_URL:-http://localhost}"
ASK_PATH="${ASK_PATH:-/api/ask}"
ASK_BODY="${ASK_BODY:-}"
[ -n "$ASK_BODY" ] || ASK_BODY='{"question":"CHANGE ME"}'
EXPECT_FACT="${EXPECT_FACT:-}"
SOURCE_REGEX="${SOURCE_REGEX:-[Ss]ource|\\[[0-9]+\\]}"
AB_REQUESTS="${AB_REQUESTS:-5000}"
AB_CONCURRENCY="${AB_CONCURRENCY:-50}"
BURST="${BURST:-40}"
MAX_WEB="${MAX_WEB:-6}"
MIN_WEB="${MIN_WEB:-3}"

mkdir -p "$RESULTS_DIR"
TS="$(date +%Y%m%d-%H%M%S)"
PASS=0; FAIL=0; SKIP=0
CUR_LOG=""

say() { echo "$*" | tee -a "$CUR_LOG"; }
record() {   # record PASS|FAIL|SKIP "message"
  case "$1" in PASS) PASS=$((PASS+1));; FAIL) FAIL=$((FAIL+1));; SKIP) SKIP=$((SKIP+1));; esac
  say "[$1] $2"
}
start_log() {  # start_log <name>
  CUR_LOG="$RESULTS_DIR/$1-$TS.log"
  : > "$CUR_LOG"
  say "=== $1 test  $(date -Is) ==="
  say "commit: $(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)  base_url: $BASE_URL"
}

cid() {  # cid <compose-service> -> container ids
  docker ps -q --filter "label=com.docker.compose.project=$PROJECT_NAME" \
               --filter "label=com.docker.compose.service=$1"
}
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-10}" "$1" 2>/dev/null || echo 000; }

# ------------------------------------------------------------------ smoke
test_smoke() {
  start_log smoke

  local code
  code="$(http_code "$BASE_URL/")"
  if [[ "$code" =~ ^[23] ]]; then record PASS "front end reachable: GET / -> $code"
  else record FAIL "front end reachable: GET / -> $code"; fi
  code="$(http_code "$BASE_URL/healthz")"
  [ "$code" = "200" ] && record PASS "nginx /healthz -> 200" || record FAIL "nginx /healthz -> $code"

  local svc id health
  for svc in mariadb ollama-1 ollama-2; do
    id="$(cid "$svc" | head -n1)"
    if [ -z "$id" ]; then record FAIL "AI/data tier: $svc container not running"; continue; fi
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id")"
    [ "$health" = "healthy" ] && record PASS "$svc is healthy" || record FAIL "$svc health = $health"
  done

  if [ -z "$EXPECT_FACT" ]; then
    record SKIP "known fact with cited source: set EXPECT_FACT (and ASK_BODY) to enable"
  else
    local resp
    resp="$(curl -s --max-time 300 -X POST -H 'Content-Type: application/json' \
            -d "$ASK_BODY" "$BASE_URL$ASK_PATH" || true)"
    say "answer (first 600 chars): ${resp:0:600}"
    if grep -qiF -- "$EXPECT_FACT" <<<"$resp"; then record PASS "answer contains the known fact"
    else record FAIL "answer does not contain '$EXPECT_FACT'"; fi
    if grep -Eq -- "$SOURCE_REGEX" <<<"$resp"; then record PASS "answer shows a cited source"
    else record FAIL "no cited source matched /$SOURCE_REGEX/"; fi
  fi

  # Inference and database must not be reachable on the host. (Run tests/check_ports.sh from
  # Cloud Shell for the proof from outside the VPC.)
  local host p
  host="${BASE_URL#*://}"; host="${host%%/*}"; host="${host%%:*}"
  for p in 3306 5432 11434; do
    if timeout 3 bash -c "echo > /dev/tcp/$host/$p" 2>/dev/null; then
      record FAIL "port $p is reachable on $host (must be blocked)"
    else
      record PASS "port $p is closed on $host"
    fi
  done
}

# ------------------------------------------------------------------ front-end load
test_load() {
  start_log load
  command -v ab >/dev/null 2>&1 || { record FAIL "ab not installed: sudo apt-get install -y apache2-utils"; return; }
  pgrep -f autoscale.sh >/dev/null 2>&1 || say "WARNING: autoscaler is not running; scaling to $MAX_WEB will not happen"

  say "--- containers before"
  docker ps --filter "label=com.docker.compose.project=$PROJECT_NAME" \
    --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' | tee -a "$CUR_LOG"

  # Count web containers every 2 seconds while the test runs.
  local samples; samples="$(mktemp)"
  ( while true; do cid web | wc -l >> "$samples"; sleep 2; done ) &
  local sampler=$!
  local started; started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  say "--- ab -n $AB_REQUESTS -c $AB_CONCURRENCY $BASE_URL/"
  local about; about="$(ab -n "$AB_REQUESTS" -c "$AB_CONCURRENCY" "$BASE_URL/" 2>&1)"
  echo "$about" >> "$CUR_LOG"; echo "$about" | grep -E 'Complete requests|Failed requests|Non-2xx|Requests per second|Time per request|Percentage|  50%|  95%|  99%' || true

  sleep 3
  kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
  local maxweb; maxweb="$(sort -n "$samples" | tail -n1)"; maxweb="${maxweb:-0}"
  say "web containers sampled during test (count x occurrences):"; sort -n "$samples" | uniq -c | tee -a "$CUR_LOG"
  rm -f "$samples"

  local failed non2xx
  failed="$(awk '/^Failed requests:/{print $3}' <<<"$about")"; failed="${failed:-unknown}"
  non2xx="$(awk '/^Non-2xx responses:/{print $3}' <<<"$about")"; non2xx="${non2xx:-0}"
  [ "$failed" = "0" ] && record PASS "no failed requests (Failed requests: 0)" || record FAIL "Failed requests: $failed"
  [ "$non2xx" = "0" ] && record PASS "no non-2xx responses" || record FAIL "Non-2xx responses: $non2xx"

  # Which containers served traffic: Nginx logs the upstream address of every request.
  local nginx_id; nginx_id="$(cid nginx | head -n1)"
  local served; served="$(docker logs --since "$started" "$nginx_id" 2>&1 | grep -o 'upstream=[0-9.]*:[0-9]*' | sed 's/upstream=//; s/:[0-9]*$//' | sort | uniq -c)"
  say "--- requests served per web container IP"; say "$served"
  local missing=0 id ip
  for id in $(cid web); do
    ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$id" | awk '{print $1}')"
    ipre="${ip//./\.}"; if grep -qE " ${ipre}\$" <<<"$served"; then say "  $(docker inspect -f '{{.Name}}' "$id" | tr -d /) ($ip) served traffic"
    else say "  $(docker inspect -f '{{.Name}}' "$id" | tr -d /) ($ip) served NO traffic"; missing=$((missing+1)); fi
  done
  [ "$missing" -eq 0 ] && record PASS "all web containers served traffic" || record FAIL "$missing web container(s) served no traffic"

  say "--- containers after"
  docker ps --filter "label=com.docker.compose.service=web" --format '{{.Names}}  {{.Status}}' | tee -a "$CUR_LOG"
  if [ "$maxweb" -ge "$MAX_WEB" ]; then record PASS "scaling reached $maxweb web containers"
  else record FAIL "scaling peaked at $maxweb of $MAX_WEB (rerun, raise AB_REQUESTS, or lower UP_PCT)"; fi
}

# ------------------------------------------------------------------ rate limit
test_ratelimit() {
  start_log ratelimit
  say "--- $BURST simultaneous POSTs to $BASE_URL$ASK_PATH"
  local codes
  codes="$(seq 1 "$BURST" | xargs -P "$BURST" -I{} curl -s -o /dev/null -w '%{http_code}\n' --max-time 60 \
            -X POST -H 'Content-Type: application/json' -d "$ASK_BODY" "$BASE_URL$ASK_PATH")"
  say "response codes (count code):"; sort <<<"$codes" | uniq -c | tee -a "$CUR_LOG"

  local n429 other
  n429="$(grep -c '^429$' <<<"$codes" || true)"
  other=$((BURST - n429))
  [ "$n429" -ge 1 ] && record PASS "HTTP 429 returned for $n429 of $BURST requests" || record FAIL "no 429 returned during the burst"
  [ "$other" -ge 1 ] && record PASS "$other requests were still allowed through" || record FAIL "every request was blocked"

  say "--- recovery check (waiting 10 s)"; sleep 10
  local code
  code="$(http_code "$BASE_URL/healthz")"; [ "$code" = "200" ] && record PASS "/healthz -> 200 after burst" || record FAIL "/healthz -> $code after burst"
  code="$(http_code "$BASE_URL/")";        [[ "$code" =~ ^[23] ]] && record PASS "front end -> $code after burst" || record FAIL "front end -> $code after burst"
  local web; web="$(cid web | wc -l | tr -d ' ')"
  [ "$web" -ge "$MIN_WEB" ] && record PASS "$web web containers still running" || record FAIL "only $web web containers running"
}

summary() {
  CUR_LOG="$RESULTS_DIR/summary-$TS.log"
  say "=== summary $(date -Is): PASS=$PASS FAIL=$FAIL SKIP=$SKIP ==="
  [ "$FAIL" -gt 0 ] && exit 1
  [ "$SKIP" -gt 0 ] && exit 2
  exit 0
}

case "${1:-all}" in
  smoke)     test_smoke ;;
  load)      test_load ;;
  ratelimit) test_ratelimit ;;
  all)       test_smoke; test_load; test_ratelimit ;;
  *) echo "usage: $0 [smoke|load|ratelimit|all]"; exit 64 ;;
esac
summary