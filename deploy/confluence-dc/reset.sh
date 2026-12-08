#!/usr/bin/env bash
# Recover a sandbox whose setup was interrupted.
#
# The failure this exists for: Confluence is killed (or the container is
# restarted) while the database step is running. Its home directory keeps a
# Lucene lock, and from then on every request dies with
#
#   LockReleaseFailedException: Cannot forcefully unlock a NativeFSLock which is
#   held by another indexer component: .../confluence/index/write.lock
#   ... then: Spring Application context has not been set
#
# Setup is then half-written on both sides (a schema in Postgres, a
# `confluence.cfg.xml` stuck at `setupStep=setuppaths`). Nothing here deletes:
# the old home is moved into `broken-<timestamp>/` inside the volume, the
# database schema is re-created, and Confluence renders a fresh config on start.
#
#   ./reset.sh          # back to a fresh, unlicensed wizard
#
# The licence key is lost with the old home (it is server-id bound and the new
# install gets a new id), so have a trial key ready.

set -euo pipefail
cd "$(dirname "$0")"

STAMP=$(date +%Y%m%d-%H%M%S)

echo "→ stopping Confluence"
docker compose stop confluence

echo "→ backing up and re-creating the schema"
docker compose exec -T db pg_dump -U confluence -d confluence \
  > "/tmp/confluence-dc-schema-$STAMP.sql"
docker compose exec -T db psql -U confluence -d confluence \
  -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;' >/dev/null

echo "→ moving the old home aside"
docker compose run --rm --no-deps --entrypoint bash confluence -lc "
  cd /var/atlassian/application-data/confluence &&
  mkdir -p broken-$STAMP &&
  find . -maxdepth 1 -mindepth 1 ! -name 'broken-*' -exec mv {} broken-$STAMP/ \; &&
  ls -d broken-*
"

echo "→ starting Confluence (renders a fresh confluence.cfg.xml)"
docker compose start confluence

echo
echo "Done. Old home kept in the volume at broken-$STAMP/;"
echo "schema dump kept at /tmp/confluence-dc-schema-$STAMP.sql."
echo "Open http://localhost:8090 and run the setup wizard again."
