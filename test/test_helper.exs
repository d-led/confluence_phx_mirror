# The scale suite builds a mirror a thousand spaces wide before it measures
# anything, so it is opt-in: `mix test --only scale` (see `scale_test.exs`).
#
# `:postgres_only` marks what the tool cannot do, as opposed to what it does
# differently. The deployment answers search through the CQL its reader UI speaks,
# matches comments too, and recalls a fragment from inside a word; the tool has
# its own index (FTS5, `Search.Lite`), which takes filters rather than a query
# language, indexes a page's own title and body, and ranks by `bm25`. Those tests
# describe the deployment's search, so the SQLite job does not run them — and
# says so, rather than skipping quietly.
#
# `:sqlite_only` is the other half: what only the tool's store has. The FTS5
# index is one of those, and a test of it in the Postgres job would describe a
# table that is not there.
exclude =
  if Application.get_env(:confluence_phx_mirror, :sqlite_suite) do
    [:scale, :postgres_only]
  else
    [:scale, :sqlite_only]
  end

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(ConfluencePhxMirror.Repo, :manual)

# One committed copy of the demo site, before any test opens a transaction.
#
# `demo_snapshot!` asks the sync for the demo site; on an empty database that is
# ~1.2 s of inserts, and it is what most of this suite spends its time on — not
# because the sync is slow but because it writes every page, comment, attachment
# and blob again in every test. With the site already mirrored the same call is
# a read and a compare: 134 ms, and it writes no page at all.
#
# Writing no page is the other half of the point. Two tests that both insert the
# same demo page ids meet on the same unique keys, and one waits for the other
# to commit — which is why seeded files have had to run one at a time. A run
# that finds nothing to write has nothing to collide on.
#
# This seed is committed, not part of a test's transaction: every test sees it,
# none rolls it back. It is idempotent — on a database that already has the site
# the run finds nothing to do.
Ecto.Adapters.SQL.Sandbox.unboxed_run(ConfluencePhxMirror.Repo, fn ->
  {:ok, _run} =
    ConfluencePhxMirror.Sync.run(:snapshot,
      gate: ConfluencePhxMirror.UnclaimedGate,
      trigger: "the test suite, once, before any test"
    )

  :ok
end)

# The base's blob files, so `Fixtures.clean_blobs/0` can tell what a *test* wrote
# from what the suite seeded before any test ran.
:persistent_term.put(
  {ConfluencePhxMirror.Fixtures, :base_blobs},
  ConfluencePhxMirror.Fixtures.blob_files()
)

# The suite runs as an empty plugins folder. The default is the operator's own
# data directory, which on a developer's machine has scripts in it — a suite that
# read them would be a suite about somebody's checkout, and every export in it
# would be rewritten by somebody's rule.
ConfluencePhxMirror.Plugins.load("/nonexistent/cm-plugins")
