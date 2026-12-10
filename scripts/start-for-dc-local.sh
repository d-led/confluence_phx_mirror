#!/usr/bin/env bash
#
# The dev server, reading the Confluence Data Center in deploy/confluence-dc.
#
#   scripts/start-for-dc-local.sh
#   PORT=4022 scripts/start-for-dc-local.sh
#
# `mix phx.server`, not a release: code reloads, and a page that breaks shows its
# stack trace on this terminal. Nothing has to be exported first — the defaults
# are the DC install's own (`deploy/confluence-dc/docker-compose.yml` listens on
# :8090, and its wizard sets up admin/admin) — and everything may be overridden
# from the environment:
#
#   PORT         where the mirror listens                      4011
#   SITE         the Confluence address                        http://localhost:8090
#   DC_USER      that install's administrator                  admin
#   DC_PASSWORD  that administrator's password                 admin
#   ADMIN_EMAIL  the reader the proxy says you are             a@dmin.com
#   POOL_SIZE    Postgres connections this server opens        15
#   RATE_LIMIT_PER_MINUTE  reader limit per address            0 (off)
#   LOG_LEVEL    debug, info, warning, error                    info
#
# The reader limits are off here on purpose: a development server that answers
# 429 after four page loads teaches nothing, and a load test against it measures
# the limiter. Turn them on the way a deployment has them — 240 HTML, 120 API and
# 480 attachments a minute per address — with
#
#   RATE_LIMIT_PER_MINUTE=240 scripts/start-for-dc-local.sh
#
# or set one scope at a time (`CM_RATE_LIMIT_HTML_PER_MINUTE`,
# `CM_RATE_LIMIT_API_PER_MINUTE`, `CM_RATE_LIMIT_ATTACHMENTS_PER_MINUTE`).
# `CM_READER_RATE_LIMIT_PER_MINUTE` in the environment wins over both.
#
# For a load test, also silence the request lines:
#
#   LOG_LEVEL=warning scripts/start-for-dc-local.sh
#
# A dev server is not a capacity number even then: it renders with HEEx debug
# annotations (twice the bytes on the wire) and stats every static path on the
# way to the router. docs/performance.md has the release's numbers for that.
#
# The source is `CM_SOURCE=http` with `CM_CONFLUENCE_EDITION=data_center`: the
# DC REST surface takes basic auth (a user and password), not Cloud's bearer
# token, so a token sitting in this shell is cleared rather than sent to it.
#
# The reader is whoever the reverse proxy says — `CM_PROXY_AUTH=true` with
# `CM_ADMINS` seeding the administrator — so a fresh checkout has somebody to be
# without a sign-in screen.

set -euo pipefail

cd "$(dirname "$0")/.."

PORT=${PORT:-4011}
SITE=${SITE:-http://localhost:8090}
DC_USER=${DC_USER:-admin}
DC_PASSWORD=${DC_PASSWORD:-admin}
POOL_SIZE=${POOL_SIZE:-15}
ADMIN_EMAIL=${ADMIN_EMAIL:-a@dmin.com}
# `0` is the mirror's way of saying "no reader limit at all" (see
# config/runtime.exs), not a limit of zero requests.
RATE_LIMIT_PER_MINUTE=${RATE_LIMIT_PER_MINUTE:-0}
LOG_LEVEL=${LOG_LEVEL:-info}

compose="docker compose -f deploy/confluence-dc/docker-compose.yml up -d"
url="http://localhost:$PORT"

# Confluence answers :8090 only once Confluence itself is up, minutes after the
# container starts, so this asks the port for any HTTP answer rather than
# trusting `docker ps`. A mirror started against a site that is not there is a
# page of 401s with no hint in it, which is the guessing this script removes.
if ! curl -s -m 5 -o /dev/null "$SITE/" 2>/dev/null; then
  cat <<EOF

Nothing is answering at $SITE.

Start the Data Center install first (its first boot takes 3-6 minutes):

    $compose

then run this script again. Its administrator is $DC_USER, and its address is
what SITE defaults to.

EOF
  exit 1
fi

export PORT POOL_SIZE
export CM_SOURCE=http
export CM_CONFLUENCE_EDITION=data_center
export CM_CONFLUENCE_SITE="$SITE"
export CM_DC_USERNAME="$DC_USER"
export CM_DC_PASSWORD="$DC_PASSWORD"
export CM_PROXY_AUTH=true
export CM_ADMINS="$ADMIN_EMAIL"
export MIRROR_AUTO_ADMIN=0
# A Cloud token in this shell belongs to some other site; this one never sees it.
export CM_ATL_TOKEN=
export CM_READER_RATE_LIMIT_PER_MINUTE="${CM_READER_RATE_LIMIT_PER_MINUTE:-$RATE_LIMIT_PER_MINUTE}"
export LOG_LEVEL

limit="off"
if [ "$CM_READER_RATE_LIMIT_PER_MINUTE" != "0" ]; then
  limit="$CM_READER_RATE_LIMIT_PER_MINUTE a minute per address"
fi

echo "source: $SITE (data_center, $DC_USER)"
echo "mirror: $url"
echo "reader rate limit: $limit"
echo "log level: $LOG_LEVEL"
echo

mix ecto.migrate
exec mix phx.server
