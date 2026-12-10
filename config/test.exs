import Config

# Which engine the suite runs against. Postgres is the deployment's; SQLite is the
# one the desktop tool keeps its catalogue in, and the two are not interchangeable
# in ways that matter — `LIMIT NULL` is "no limit" to one and a datatype error to
# the other, `OFFSET` alone is fine in one and a syntax error in the other, and a
# column Postgres was told to relax stays `NOT NULL` in SQLite. Each difference
# has already cost a bug that the other engine's tests could not see, so CI runs
# the same suite twice.
#
# The adapter is `Application.compile_env` in `ConfluencePhxMirror.Repo`, so this
# has to be read at compile time: a second job builds with the variable set, and
# locally the two runs need separate build paths or a `mix compile --force`:
#
#   CM_TEST_ADAPTER=sqlite MIX_BUILD_PATH=_build/sqlite mix test
#
# The suite's JUnit XML, which CI uploads and renders as a per-test report (see
# `.github/workflows/ci.yml`). The formatter is only in a run that names it, so
# this section is inert on a laptop; what it fixes is where the file lands. The
# default is the app's build path, and there are two of those (`_build` and
# `_build/sqlite`, one per engine), so CI would have to know which run it is
# looking at. One directory at the root instead.
#
# The file and its line are in the report because that is what a check
# annotation points at: without them a failure is annotated on the module, not on
# the assertion that failed.
config :junit_formatter,
  report_dir: "test-results",
  report_file: "junit.xml",
  automatic_create_dir?: true,
  include_filename?: true,
  include_file_line?: true

sqlite? = System.get_env("CM_TEST_ADAPTER") == "sqlite"

if sqlite? do
  # The same three keys `config/desktop.exs` sets, and for the same reason: the
  # adapter picks the engine, and the two list types tell every schema that a
  # column Postgres stores as `text[]` is JSON text here. Leaving them out does
  # not fail loudly — it builds a schema whose lists are arrays against columns
  # that are JSON, and the suite then fails in queries rather than in setup.
  config :confluence_phx_mirror,
    repo_adapter: Ecto.Adapters.SQLite3,
    string_list_type: ConfluencePhxMirror.Schema.JSONList,
    integer_list_type: ConfluencePhxMirror.Schema.JSONList

  # A file, not `:memory:`: the sandbox hands each test its own connection out of
  # a pool, and every one of them has to see the same database.
  #
  # The pool is there for boot (Oban checks out a connection of its own to verify
  # its migrations) but only one test writes at a time — `DataCase.setup_sandbox/1`
  # takes a lock for the length of a test when this suite runs, because SQLite
  # allows a single writer and a deferred `BEGIN` does not wait for one (it
  # answers "Database busy" at once, whatever `busy_timeout` says). One test at a
  # time is also what the tool's single connection does in production.
  config :confluence_phx_mirror, ConfluencePhxMirror.Repo,
    database: Path.expand("../tmp/test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
    pool: Ecto.Adapters.SQL.Sandbox,
    pool_size: System.schedulers_online() * 3,
    journal_mode: :wal,
    busy_timeout: 5_000

  # Oban's default notifier and engine are Postgres's; the tool points both at
  # SQLite (`config/desktop.exs`), and a test run that leaves them alone spends
  # its time failing to reach a database that is not there.
  config :confluence_phx_mirror, Oban,
    testing: :manual,
    engine: Oban.Engines.Lite,
    queues: false,
    plugins: false

  # The tool's own screens are part of what SQLite changes, and they only exist
  # in the desktop build's source tree.
  config :confluence_phx_mirror, :sqlite_suite, true
else
  # Configure your database
  #
  # The MIX_TEST_PARTITION environment variable can be used
  # to provide built-in test partitioning in CI environment.
  # Run `mix help test` for more information.
  config :confluence_phx_mirror, ConfluencePhxMirror.Repo,
    username: "postgres",
    password: "postgres",
    hostname: "localhost",
    database: "confluence_phx_mirror_test#{System.get_env("MIX_TEST_PARTITION")}",
    pool: Ecto.Adapters.SQL.Sandbox,
    # The suite is concurrent by design (most files are `async: true`), and every
    # running test holds an owner connection of its own while its LiveViews and
    # tasks check out more. Two per scheduler starved the pool: tests queued past
    # the 15 s checkout and the whole file looked broken.
    pool_size: System.schedulers_online() * 3
end

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :confluence_phx_mirror, ConfluencePhxMirrorWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "LJ4dfhf+oxVOz5DXoeVutkPU2KhuMpYsFInNzIWQeOgF5xRHeayQfrtjuBVLX1w7",
  server: false

# In test we don't send emails, we assert on them
config :confluence_phx_mirror, ConfluencePhxMirror.Mailer, adapter: Swoosh.Adapters.Test

# Oban runs manually in tests: each test drives the jobs it cares about.
# See https://hexdocs.pm/oban/testing.html
config :confluence_phx_mirror, Oban,
  testing: :manual,
  queues: false,
  plugins: false

config :confluence_phx_mirror,
  # Off, unlike development. A test that needs an identity signs one in
  # (`ConnCase.log_in/2`), so nothing global changes under a concurrent suite;
  # `AutoAdminTest` turns the flag on for the tests that are about the flag
  # itself.
  auto_admin: false,
  # The nightly purge never runs here: the worker is driven by a test that asks
  # for it, so a test's trashed rows cannot disappear under it.
  trash: [retention_days: 30],
  self_signup: true,
  # Per partition, like the database: two suites in one checkout (a second
  # agent, a watcher) would otherwise delete each other's blobs mid-run, and the
  # failures look like the code rather than like the directory.
  blob_root: "tmp/mirror_test#{System.get_env("MIX_TEST_PARTITION")}",
  # Exports are written here for the same reason, and so that the suite never
  # writes an archive into the machine's own data directory — which is what the
  # default would otherwise be (`ConfluencePhxMirror.Export.Folder`).
  export_tmp_dir: "tmp/export_test#{System.get_env("MIX_TEST_PARTITION")}",
  # Argon2 is memory-hard on purpose; the suite pays for the algorithm, not for
  # the production cost of it (16 MiB and two passes per token check).
  token_hash_params: [t_cost: 1, m_cost: 3, parallelism: 1],
  reader_rate_limit: [
    enabled: true,
    html: [limit: 1_000, period_ms: 60_000],
    api: [limit: 1_000, period_ms: 60_000],
    attachments: [limit: 1_000, period_ms: 60_000]
  ],
  notifications: [enabled: true, digest_hour_utc: 8],
  # The sender a test suite sends from. It matches the fallback the message
  # builders carry, so a mail means the same thing whether or not a test has
  # applied the settings (`Mailer.configure/0` is skipped in the suite).
  mail_from: {"Confluence Mirror", "mirror@localhost"},
  webhooks: [secret: "test-webhook-secret", require_signature: false]

# The route is compiled in so the suite can prove it is administrator-only.
config :confluence_phx_mirror, admin_dashboard: true

config :confluence_phx_mirror, ConfluencePhxMirror.Confluence.DemoSource,
  sync_interval_seconds: 0,
  # The SQL sandbox hands a test one connection, so detailing pages in
  # parallel here would just queue behind it. Production reads this from
  # `CM_SYNC_CONCURRENCY`.
  sync_concurrency: 1

# Tests talk to stubbed HTTP transports, so the client-side pacing must not turn
# a unit test into a minute-long wait.
config :confluence_phx_mirror, ConfluencePhxMirror.Confluence.HttpSource,
  requests_per_second: 1_000,
  burst: 1_000

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
