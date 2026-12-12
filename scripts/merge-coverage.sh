#!/usr/bin/env bash
#
# Merge both legs' coverage into the file the CRAP ranking reads.
#
# `mix cover` exports the Postgres leg. The tool's own engine cannot run there —
# its search index is an FTS5 table Postgres does not have — so the `:sqlite_only`
# tests run on the tool's build instead, and a ranking that reads the Postgres
# export alone scores that code as if nothing tested it: `Search.Lite.run/6` and
# `load/2` were reported at CRAP 20, coverage 0.00 %, while `lite_index_test.exs`
# was asking them real questions in the other leg.
#
# So: run the engine-specific tests on the tool's build, merge their coverage with
# the Postgres export, and leave the result at `cover/merged.coverdata`. Called by
# the `complexity` alias, so `mix complexity` — and therefore `mix precommit` and
# CI — rank what the gates actually exercise.
#
#   scripts/merge-coverage.sh        export the tool's leg and merge (silent when it works)
#
# Exit status is non-zero when the Postgres export is missing (nothing was run
# with coverage, so there is nothing to rank) or either step fails.

set -euo pipefail

cd "$(dirname "$0")/.."

if [[ ! -f cover/default.coverdata ]]; then
  echo "cover/default.coverdata is missing: run 'mix cover' first" >&2
  exit 1
fi

report=$(mktemp -t coverage-merge.XXXXXX)
trap 'rm -f "$report"' EXIT

# The tool's leg: only the tests the Postgres leg excludes, which is the code the
# ranking would otherwise score blind.
if ! CM_TEST_ADAPTER=sqlite MIX_BUILD_PATH=_build/sqlite MIX_ENV=test \
  mix test --only sqlite_only --cover --export-coverage sqlite --max-cases 1 \
  >"$report" 2>&1; then
  tail -n 30 "$report" >&2
  exit 1
fi

if [[ ! -f cover/sqlite.coverdata ]]; then
  echo "cover/sqlite.coverdata was not written; see $report" >&2
  exit 1
fi

MIX_ENV=test mix run --no-start -e '
  :cover.start()
  :ok = :cover.import(~c"cover/default.coverdata")
  :ok = :cover.import(~c"cover/sqlite.coverdata")
  :ok = :cover.export(~c"cover/merged.coverdata")
' >"$report" 2>&1 || {
  tail -n 30 "$report" >&2
  exit 1
}

echo "coverage: cover/default.coverdata + cover/sqlite.coverdata → cover/merged.coverdata"
