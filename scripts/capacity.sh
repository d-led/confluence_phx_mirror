#!/usr/bin/env bash
#
# The out-of-process half of performance work: how many readers a release
# answers, found by raising an arrival rate until the tail breaks.
#
#   scripts/capacity.sh                              # 100 200 350 400 rps
#   scripts/capacity.sh --rates 200 800              # the rates you want
#   scripts/capacity.sh --duration 30s --no-build
#   scripts/capacity.sh --db confluence_phx_mirror_dev_synthetic
#   scripts/capacity.sh --base-url http://mirror:4000   # measure what is running
#
# Why a release and not the dev server: `config/dev.exs` annotates every HEEx
# node and reloads code per request, so a dev server's ceiling is a limit of the
# dev server — it saturates a little under 200 rps where the same build as a
# release answers 200 rps with a 16 ms p95. Numbers from the two are not
# comparable, which is why this script builds one and starts it, and why
# `--base-url` prints the size of `/` — a dev server's is about twice a release's.
#
# What it sets up so nobody has to remember it (each of these was a measurement
# that lied until it was fixed):
#   * LOG_LEVEL=warning        — a request line per request is a measurable cost
#   * CM_SYNC_INTERVAL_SECONDS=0 and a raised reader rate limit — otherwise you
#     measure the sync and the limiter, not the mirror
#   * CM_CONFLUENCE_SITE     — a host that resolves to no mirrored site is 404,
#     so a release without it serves an empty shell
#   * MIRROR_AUTO_ADMIN + MIRROR_ALLOW_UNSAFE_IDENTITY — k6's content discovery
#     goes through /wiki/rest/api/*, which a release refuses anonymously (401).
#     This is a local load rig against a local database, not a deployment.
#   * ulimit -n, a free port, and a wait for /health before the first run
#   * kill -TERM on the listener — `bin/<app> stop` wants the release's own
#     cookie and answers `:noconnection` when it does not have it
#
# The database defaults to the one the dev server for the configured site uses,
# so `CM_CONFLUENCE_SITE=https://site scripts/capacity.sh` measures that mirror.
# It is opened read-mostly: the sync is off, nothing writes.

set -euo pipefail

cd "$(dirname "$0")/.."

rates=(100 200 350 400)
duration="60s"
port="4100"
db=""
site="${CM_CONFLUENCE_SITE:-}"
base_url=""
build=1
out_dir="var/k6"

usage() {
  sed -n '3,10p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rates)
      read -r -a rates <<< "${2:?--rates wants a list, for example \"100 200 400\"}"
      shift 2
      ;;
    --duration) duration="${2:?--duration wants a k6 duration, for example 60s}" ; shift 2 ;;
    --db) db="${2:?--db wants a database name}" ; shift 2 ;;
    --site) site="${2:?--site wants a URL, for example https://site.atlassian.net}" ; shift 2 ;;
    --port) port="${2:?--port wants a number}" ; shift 2 ;;
    --base-url) base_url="${2:?--base-url wants a URL}" ; shift 2 ;;
    --no-build) build=0 ; shift ;;
    --out) out_dir="${2:?--out wants a directory}" ; shift 2 ;;
    -h | --help) usage ; exit 0 ;;
    *) echo "unknown argument: $1" >&2 ; usage >&2 ; exit 64 ;;
  esac
done

if ! command -v k6 >/dev/null 2>&1; then
  echo "k6 is not installed: brew install k6 (or see https://k6.io/docs/get-started/installation/)" >&2
  exit 1
fi

release_pid=""

stop_release() {
  if [[ -z $release_pid ]]; then
    return 0
  fi
  echo "== stopping the release (pid $release_pid)"
  kill -TERM "$release_pid" 2>/dev/null || true
  for _ in $(seq 1 40); do
    kill -0 "$release_pid" 2>/dev/null || return 0
    sleep 0.25
  done
  echo "the release did not exit on SIGTERM; leaving pid $release_pid alone" >&2
}

trap 'stop_release' EXIT INT TERM

start_release() {
  local bin="_build/prod/rel/confluence_phx_mirror/bin/confluence_phx_mirror"

  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "port $port is already in use — stop that server or pass --port" >&2
    exit 1
  fi

  if [[ $build == 1 ]]; then
    echo "== building the release (scripts/mix_release.sh)"
    ./scripts/mix_release.sh >/dev/null
  elif [[ ! -x $bin ]]; then
    echo "no release at $bin — drop --no-build or run scripts/mix_release.sh" >&2
    exit 1
  fi

  if [[ -z $db ]]; then
    # The same derivation the dev server uses: the site picks the database.
    # `env -u DATABASE_URL` because a URL in the environment would win over it.
    db="$(env -u DATABASE_URL MIX_ENV=dev ${site:+CM_CONFLUENCE_SITE="$site"} \
      ${site:+CM_SOURCE=live} mix run --no-start \
      -e 'IO.puts(ConfluencePhxMirror.Repo.config()[:database])' 2>/dev/null | tail -1)"
    if [[ -z $db ]]; then
      echo "could not work out the database; pass --db" >&2
      exit 1
    fi
  fi

  echo "== starting the release: database $db, ${site:-the demo source}, port $port"
  ulimit -n 65536 2>/dev/null || true

  local envs=(
    "DATABASE_URL=ecto://postgres:postgres@localhost:5432/$db"
    "SECRET_KEY_BASE=$(openssl rand -hex 64)"
    "POOL_SIZE=${POOL_SIZE:-20}"
    "LOG_LEVEL=warning"
    "CM_SYNC_INTERVAL_SECONDS=0"
    "CM_READER_RATE_LIMIT_PER_MINUTE=${CM_READER_RATE_LIMIT_PER_MINUTE:-600000}"
    "MIRROR_AUTO_ADMIN=1"
    "MIRROR_ALLOW_UNSAFE_IDENTITY=1"
    "PHX_SERVER=true"
    "PORT=$port"
  )

  if [[ -n $site ]]; then
    envs+=("CM_SOURCE=live" "CM_CONFLUENCE_SITE=$site")
  else
    envs+=("CM_SOURCE=demo")
  fi

  env "${envs[@]}" "$bin" start &
  release_pid=$!

  # The wrapper execs the VM, but the listener is the pid that must be signalled.
  for _ in $(seq 1 60); do
    if curl -sf -o /dev/null "http://localhost:$port/health"; then
      release_pid="$(lsof -nP -iTCP:"$port" -sTCP:LISTEN -t | head -1)"
      echo "== healthy on http://localhost:$port (pid $release_pid)"
      return 0
    fi
    sleep 0.5
  done

  echo "the release never answered /health; its output is above" >&2
  exit 1
}

if [[ -n $base_url ]]; then
  if ! curl -sf -o /dev/null "$base_url/health"; then
    echo "no healthy mirror at $base_url/health" >&2
    exit 1
  fi
  served="$(curl -sf "$base_url/" 2>/dev/null | wc -c | tr -d ' ')"
  echo "== measuring $base_url as it stands"
  echo "   / answers ${served:-0} bytes. A dev server annotates every HEEx node and"
  echo "   sends about twice what a release does, so check that number against a"
  echo "   release before believing the timings (docs/performance.md)."
else
  start_release
  base_url="http://localhost:$port"
fi

mkdir -p "$out_dir"
stamp="$(date +%Y%m%d-%H%M%S)"
summary="$out_dir/capacity-$stamp.tsv"
: > "$summary"

echo
for rate in "${rates[@]}"; do
  echo "== asking for $rate req/s for $duration"
  # A crossed threshold is the point of the exercise, not a failure of it: the
  # `throughput` profile's p95 target is a deployment target, and this profile
  # is run until it is crossed.
  k6 run \
    -e "PROFILE=throughput" \
    -e "RPS=$rate" \
    -e "DURATION=$duration" \
    -e "BASE_URL=$base_url" \
    --summary-export "$out_dir/throughput-$rate-$stamp.json" \
    k6-load-tests/reader.js > "$out_dir/throughput-$rate-$stamp.txt" 2>&1 || true

  if ! command -v jq >/dev/null 2>&1; then
    echo "  jq is not installed, so this is k6's own summary:"
    grep -E 'http_reqs|http_req_duration|http_req_failed|dropped_iterations' \
      "$out_dir/throughput-$rate-$stamp.txt" || true
    continue
  fi

  jq -r \
    --argjson asked "$rate" \
    '[
       $asked,
       (.metrics.http_reqs.rate // 0),
       (.metrics.http_req_duration.med // 0),
       (.metrics.http_req_duration["p(95)"] // 0),
       (.metrics.http_req_duration["p(99)"] // 0),
       (.metrics.dropped_iterations.count // 0),
       ((.metrics.http_req_failed.rate // .metrics.http_req_failed.value // 0) * 100)
     ] | @tsv' "$out_dir/throughput-$rate-$stamp.json" >> "$summary"
done

if [[ -s $summary ]]; then
  echo
  printf '%-8s %8s %9s %9s %9s %8s %7s\n' asked served med_ms p95_ms p99_ms dropped failed
  awk -F'\t' '{printf "%-8d %8.1f %9.1f %9.1f %9.1f %8d %6.2f%%\n", $1, $2, $3, $4, $5, $6, $7}' "$summary"
  echo
  echo "read it as: served below asked, or a tail far above the median, is where"
  echo "the queue started. The reports are in $out_dir."
fi

stop_release
trap - EXIT INT TERM
