import Config

# The one-container edition: the server — the same screens, the same sync, the
# same admin — with its store on SQLite instead of Postgres, so the whole mirror
# is one process and one volume and there is no database server to run beside it.
#
# It is the *server*, not the desktop tool. `lib_desktop` is not compiled here at
# all: the tool is a window on one person's machine, with a Rust keyring NIF over
# the operating system's credential store and a workspace in that person's data
# directory, and neither is container material.
#
# Everything the server edition says about itself — the digested asset manifest,
# `/admin/runtime`, the catalogue gauges, Swoosh's HTTP client — is the same here,
# so it is imported rather than copied: a setting that has to be changed twice is
# a setting that will be changed once.
import_config "prod.exs"

# Except the TLS redirect. This edition is reached over plain HTTP — the image
# publishes port 4000 — and `force_ssl` would answer a direct request with a
# redirect to a scheme nothing is listening for. A proxy in front of it can still
# terminate TLS and send `X-Forwarded-Proto`.
config :confluence_phx_mirror, ConfluencePhxMirrorWeb.Endpoint, force_ssl: false

config :confluence_phx_mirror,
  # Read when `ConfluencePhxMirror.Repo` compiles, which is why the store is an
  # environment and not a switch at boot. dev, test and prod never set it, so they
  # keep building the same module on Postgres.
  repo_adapter: Ecto.Adapters.SQLite3,
  # The columns Postgres stores as `text[]` are JSON text here. The schemas read
  # these two keys when they compile, so a list column and its storage agree.
  string_list_type: ConfluencePhxMirror.Schema.JSONList,
  integer_list_type: ConfluencePhxMirror.Schema.JSONList

# The queue on SQLite: Oban's own engine for it, one consumer per queue, because
# SQLite has one writer and fourteen consumers on one connection would spend
# their time queueing for it. The measurements behind the figure are in
# `config/desktop.exs`, which runs the same store.
config :confluence_phx_mirror, Oban,
  engine: Oban.Engines.Lite,
  queues: [sync: 1, notifications: 1]

config :logger, level: :info
