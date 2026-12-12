#!/usr/bin/env bash
# Runs the reader load profiles against a server that is already up and keeps
# their reports.
#
#   scripts/load-test.sh                        # smoke, then 200, then 2000
#   scripts/load-test.sh smoke 200              # only those profiles
#   scripts/load-test.sh nav2000                # navigation only, no search
#   RPS=300 DURATION=60s scripts/load-test.sh throughput   # capacity, at a rate
#   BASE_URL=http://mirror.example.com scripts/load-test.sh 200
#
# The closed-loop profiles (`200`, `2000`, `nav2000`) ramp virtual users and
# sleep between iterations, so they are bounded by their own think time: they
# answer "does it hold up as readers arrive", not "how many readers". `throughput`
# asks for a fixed arrival rate instead — `RPS` and `DURATION` are forwarded to
# it — and is the only profile that measures capacity.
#
# Capacity against a *release* (built, started and stopped for you), which is
# the number a deployment inherits: `scripts/capacity.sh`.
#
# Each profile writes var/k6/<profile>-<timestamp>.json (summary) and .txt
# (k6's own report). The summaries are what the table at the end reads, so two
# runs can be compared without opening k6's output.

set -euo pipefail

cd "$(dirname "$0")/.."

BASE_URL="${BASE_URL:-http://localhost:4000}"
OUT_DIR="${OUT_DIR:-var/k6}"
PROFILES=("$@")
if [ ${#PROFILES[@]} -eq 0 ]; then
  PROFILES=(smoke 200 2000)
fi

if ! command -v k6 >/dev/null 2>&1; then
  echo "k6 is not installed: brew install k6 (or see https://k6.io/docs/get-started/installation/)" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
written=()

echo "Mirror: $BASE_URL"
if ! curl -sf -o /dev/null "$BASE_URL/health"; then
  echo "No healthy mirror at $BASE_URL/health — start it (mix phx.server) first," >&2
  echo "or run scripts/capacity.sh, which builds and starts a release itself." >&2
  exit 1
fi

for profile in "${PROFILES[@]}"; do
  stamp="$(date +%Y%m%d-%H%M%S)"
  echo
  echo "== $profile ($stamp)"

  # `throughput` reads RPS and DURATION, and a run without them measures the
  # script's own default rather than the rate somebody meant to ask for.
  # (The `${extra[@]+...}` guard is bash 3.2, which macOS ships: an empty array
  # is an unbound variable under `set -u` there.)
  extra=()
  [[ -n ${RPS:-} ]] && extra+=(-e "RPS=$RPS")
  [[ -n ${DURATION:-} ]] && extra+=(-e "DURATION=$DURATION")

  summary="$OUT_DIR/$profile-$stamp.json"
  written+=("$summary")

  k6 run \
    -e "BASE_URL=$BASE_URL" \
    -e "PROFILE=$profile" \
    ${extra[@]+"${extra[@]}"} \
    --summary-export "$summary" \
    k6-load-tests/reader.js | tee "$OUT_DIR/$profile-$stamp.txt"
done

echo
echo "Summaries in $OUT_DIR:"
printf '%s\n' "${written[@]}"

# One table across this run alone, if jq is around; otherwise the .txt files
# have it. The folder keeps every earlier session's reports, so the table reads
# the files this invocation wrote and not whatever else is lying there.
# `dropped` is the arrival slots no worker was free to take: on a `throughput`
# run it is the clearest sign the mirror, not the test, is the limit.
if command -v jq >/dev/null 2>&1; then
  echo
  printf '%-10s %10s %8s %9s %9s %8s %8s\n' profile requests rps p95_ms p99_ms dropped errors
  for file in "${written[@]}"; do
    jq -r \
      --arg profile "$(basename "$file" | cut -d- -f1)" \
      '[
         $profile,
         (.metrics.http_reqs.count // 0),
         (.metrics.http_reqs.rate // 0),
         (.metrics.http_req_duration["p(95)"] // 0),
         (.metrics.http_req_duration["p(99)"] // 0),
         (.metrics.dropped_iterations.count // 0),
         ((.metrics.http_req_failed.rate // .metrics.http_req_failed.value // 0) * 100)
       ] | @tsv' "$file"
  done | awk -F'\t' '{printf "%-10s %10d %8.1f %9.1f %9.1f %8d %7.2f%%\n", $1, $2, $3, $4, $5, $6, $7}'
fi
