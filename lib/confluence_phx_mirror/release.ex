defmodule ConfluencePhxMirror.Release do
  @moduledoc """
  Migration entry points for a release — the vocabulary `mix ecto.*` has, for a
  host that has no Mix.

  | command | does |
  | --- | --- |
  | `migrate()` | the schema set, to the latest (`migrate(step: 1)`, `migrate(to: …)`) |
  | `migration_status()` | prints every migration, `up` or `down` |
  | `migrate_manual()` | the manual set — slow, destructive or data-only |
  | `rollback(repo, version)` | one repo, back to one version, named explicitly |
  | `create()` / `setup()` | the database, then the schema: a first deploy |

  Migrations live in two directories, and the split is `when` they may run:

    * `priv/repo/migrations` — schema changes old and new code can both live
      with. Applied on every deploy, and by the release's own start unless the
      host says it has already done it (`CM_MIGRATE_ON_BOOT=false`, which Fly's
      `release_command`, the Kubernetes Job and the Compose `migrate` service
      set).
    * `priv/repo/manual_migrations` — a data or destructive change somebody has
      to think about. Only `migrate_manual/0` applies it.

  In development and test both directories are applied together
  (`mix ecto.migrate_all`), so nobody has to remember the second one.

      bin/confluence_phx_mirror eval "ConfluencePhxMirror.Release.migration_status"
      bin/confluence_phx_mirror eval "ConfluencePhxMirror.Release.migrate"
      bin/confluence_phx_mirror eval "ConfluencePhxMirror.Release.migrate(step: 1)"
      bin/confluence_phx_mirror eval "ConfluencePhxMirror.Release.rollback(ConfluencePhxMirror.Repo, 20261211073910)"

  `eval` starts a slim VM: the app is loaded, only the repo starts, with two
  connections. It needs the same environment variables the server has.
  """

  @app :confluence_phx_mirror

  # The second directory: data and destructive changes, applied when a person
  # asks, never by a deploy.
  @manual_migrations "manual_migrations"

  @doc """
  Migrates the schema set. Defaults to the latest, `[all: true]`; also accepts
  `[step: 1]` or `[to: 20200118045751]`.

  Answers the versions it applied, per repo (`{:ok, applied, started_apps}`), as
  `Ecto.Migrator` does; on a current schema that list is empty.
  """
  @spec migrate(keyword()) :: [{:ok, [integer()], [module()]}]
  def migrate(opts \\ [all: true]) do
    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, opts))
    end
  end

  @doc """
  Prints every migration's status for the configured repos — which one a deploy
  is about to run, and which have already run.
  """
  @spec migration_status() :: [:ok]
  def migration_status do
    for repo <- repos(), do: print_migrations_for(repo)
  end

  @doc """
  Migrates the manual set. Defaults to `[all: true]`; also accepts `[step: 1]` or
  `[to: 20200118045751]`.
  """
  @spec migrate_manual(keyword()) :: [{:ok, [integer()], [module()]}]
  def migrate_manual(opts \\ [all: true]) do
    for repo <- repos() do
      path = Ecto.Migrator.migrations_path(repo, @manual_migrations)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, path, :up, opts))
    end
  end

  @doc """
  Rolls `repo` back to `version`.

  Explicit on purpose: a mirror may be configured for more than one repo, and
  "roll back the last migration on each of them" is not what anybody means when
  something has gone wrong.
  """
  @spec rollback(module(), non_neg_integer()) :: {:ok, [integer()], [module()]}
  def rollback(repo, version) do
    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Creates the databases the mirror is configured for, if they are not there.

  A provider that hands a release an empty database server has nobody to run
  `createdb` for it, so a first deploy is `setup/0` — or this, when the schema is
  applied by the deploy step itself. A database that already exists is not an
  error: that is what every deploy after the first one sees.
  """
  @spec create() :: [:ok]
  def create do
    for repo <- repos() do
      case repo.__adapter__().storage_up(repo.config()) do
        :ok ->
          IO.puts("Database created successfully")

        {:error, :already_up} ->
          IO.puts("Database already exists")

        {:error, term} ->
          IO.puts("Error creating database: #{inspect(term)}")
          raise "Could not create database"
      end
    end
  end

  @doc """
  A first deploy in one command: the databases, then the schema they serve.

  The manual set is not part of it, on purpose: those migrations exist to change
  data somebody has to think about, and a database this call just created has
  none.
  """
  @spec setup() :: [{:ok, [integer()], [module()]}]
  def setup do
    create()
    migrate()
  end

  defp print_migrations_for(repo) do
    paths = repo_migrations_path(repo)

    {:ok, repo_status, _} =
      Ecto.Migrator.with_repo(repo, &Ecto.Migrator.migrations(&1, paths), mode: :temporary)

    IO.puts(
      """
      Repo: #{inspect(repo)}
        Status    Migration ID    Migration Name
      --------------------------------------------------
      """ <>
        Enum.map_join(repo_status, "\n", fn {status, number, description} ->
          "  #{pad(status, 10)}#{pad(number, 16)}#{description}"
        end) <> "\n"
    )
  end

  defp repo_migrations_path(repo) do
    config = repo.config()
    priv = config[:priv] || "priv/#{repo |> Module.split() |> List.last() |> Macro.underscore()}"
    config |> Keyword.fetch!(:otp_app) |> Application.app_dir() |> Path.join(priv)
  end

  defp pad(content, pad) do
    content
    |> to_string()
    |> String.pad_trailing(pad)
  end

  defp repos do
    Application.load(@app)
    Application.fetch_env!(@app, :ecto_repos)
  end
end
