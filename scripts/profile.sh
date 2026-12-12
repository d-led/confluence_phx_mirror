#!/usr/bin/env bash
#
# The in-process half of performance work: what one screen costs, in statements,
# bytes and milliseconds, against a mirror large enough to show the shape of the
# read.
#
#   scripts/profile.sh                    # the reader screens, at the suite's own size
#   scripts/profile.sh --size 20x300     # the same screens, cheaply, while working
#   scripts/profile.sh reader             # just them (the default)
#   scripts/profile.sh admin              # the administrator's screens
#   scripts/profile.sh all                # both
#   scripts/profile.sh reader --cpu       # plus cprof (call counts) and eprof
#   scripts/profile.sh reader --size 1000x1000    # the size the budgets hold for
#
# A statement count is exact and does not move with the size of the mirror, so
# it is what a budget is pinned on and what a regression breaks. Wall time is
# printed beside it and never asserted — a laptop under load is not a
# regression. `docs/performance.md` (Part 1) reads the report; this script only
# makes sure the run happens with the right partition, the right sizes and a
# database that exists.
#
# With no `--size` the fixture is the suite's own: 1 000 spaces of 1 000 pages,
# which is minutes of seeding before the first screen is drawn. A run while
# working wants `--size 20x300`.
#
# What it guarantees so nobody has to remember it:
#   * its own database (MIX_TEST_PARTITION=scale) — never the suite's, never a
#     mirror's, created and migrated if it is missing;
#   * the sizes come from one place (--size, or CM_SCALE_SPACES/CM_SCALE_PAGES);
#   * the exit status is the suite's, so a broken budget fails a pipeline.

set -euo pipefail

cd "$(dirname "$0")/.."

target=reader
cpu=0
size=""

usage() {
  sed -n '3,5p;7,12p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    reader | admin | all) target="$1" ; shift ;;
    --cpu) cpu=1 ; shift ;;
    --size) size="${2:?--size wants WIDTHxDEPTH, for example 20x300}" ; shift 2 ;;
    -h | --help) usage ; exit 0 ;;
    *) echo "unknown argument: $1" >&2 ; usage >&2 ; exit 64 ;;
  esac
done

if [[ -n $size ]]; then
  if [[ ! $size =~ ^([0-9]+)x([0-9]+)$ ]]; then
    echo "--size wants WIDTHxDEPTH (spaces x pages), for example 20x300" >&2
    exit 64
  fi
  export CM_SCALE_SPACES="${BASH_REMATCH[1]}"
  export CM_SCALE_PAGES="${BASH_REMATCH[2]}"
fi

# The files, by target. `scale_test.exs` pins a reader's screens;
# `admin_scale_test.exs` draws every admin LiveView over the same fixture.
files=()
case "$target" in
  reader) files=(test/confluence_phx_mirror_web/scale_test.exs) ;;
  admin) files=(test/confluence_phx_mirror_web/scale/admin_scale_test.exs) ;;
  all) files=(test/confluence_phx_mirror_web/scale_test.exs
              test/confluence_phx_mirror_web/scale/admin_scale_test.exs) ;;
esac

export MIX_TEST_PARTITION=scale
export MIX_ENV=test

# The scale suite runs on its own partition (`MIX_TEST_PARTITION=scale`), so
# its database is this script's to create: a run should not fail because nobody
# remembered a one-off `mix ecto.create`. Both steps are idempotent — `create` on
# a database that is there is a log line.
echo "== the scale database =="
mix ecto.create --quiet
mix ecto.migrate --quiet

echo
echo "== $target: ${CM_SCALE_SPACES:-1000} spaces × ${CM_SCALE_PAGES:-1000} pages =="

if [[ $cpu == 1 ]]; then
  export CM_PROFILE=1
fi

mix test --only scale "${files[@]}"

echo
echo "statements are the budget (exact, independent of size); wall time is"
echo "reported, not asserted. Reading the report: docs/performance.md, Part 1."
