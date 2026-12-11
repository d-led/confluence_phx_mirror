defmodule ConfluencePhxMirror.ReleaseTest do
  # Not async: the migrator needs the sandbox pool in shared mode.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias ConfluencePhxMirror.Release
  alias ConfluencePhxMirror.Repo

  test "manual migrations have their own directory inside the release" do
    path = Ecto.Migrator.migrations_path(Repo, "manual_migrations")

    assert Path.basename(path) == "manual_migrations"
    assert File.dir?(path)
  end

  # `migrate/1` answers with what Ecto applied, per repo: on a schema that is
  # already current that is an empty list, which is what every deploy after the
  # first one sees.
  @tag :postgres_only
  test "migrating an up-to-date schema applies nothing" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    assert [{:ok, [], _started}] = Release.migrate()
  end

  # The manual migrations are Postgres-shaped on purpose (`priv/repo/manual_migrations`
  # rewrites Postgres rows); the tool applies the schema set alone.
  @tag :postgres_only
  test "applies the manual migrations on demand" do
    # The migrator runs DDL outside the per-test sandbox transaction, so it
    # needs the owner's connection.
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    assert [{:ok, _applied, _started}] = Release.migrate_manual()
  end

  # What a deploy is about to run, printed where an operator can see it: the
  # reason the article's pattern has a status command at all.
  @tag :postgres_only
  test "the status says which migrations ran and which are pending" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    output = capture_io(fn -> assert Release.migration_status() == [:ok] end)

    assert output =~ "Status"
    assert output =~ "up"
    assert output =~ "create_mirror_core"
  end

  # A provider hands a release an empty database server; `create/0` is what makes
  # that a deploy rather than a phone call. Running it against a database that is
  # already there is the every-deploy-after-the-first case, and it is not an
  # error.
  test "creating the database answers ok when it already exists" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    output = capture_io(fn -> assert Release.create() == [:ok] end)

    assert output =~ "Database already exists"
  end

  @tag :postgres_only
  test "a first deploy is one command: the database, then the schema" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    output = capture_io(fn -> assert [{:ok, _applied, _started}] = Release.setup() end)

    assert output =~ "Database already exists"
  end

  describe "migrations at boot" do
    test "the server applies the schema unless its host has done it" do
      server = File.read!("rel/overlays/bin/server")

      assert server =~ "./migrate"
      assert server =~ "CM_MIGRATE_ON_BOOT"
    end

    # Two instances migrating at once is the race the flag avoids, so every
    # platform that runs the migrate step itself has to say so — and it has to
    # run the step for the flag to be true.
    test "every platform with a deploy step of its own turns the boot one off" do
      platforms = %{
        "fly.toml" => ~s(release_command = "/app/bin/migrate"),
        "deploy/fly/demo/fly.toml" => ~s(release_command = "/app/bin/migrate"),
        "deploy/k8s/confluence-mirror.yaml" => "kind: Job",
        "docker-compose.demo.yml" => ~s(command: ["/app/bin/migrate"]),
        "docker-compose.site.yml" => ~s(command: ["/app/bin/migrate"])
      }

      for {path, step} <- platforms do
        contents = File.read!(path)

        assert contents =~ step, "#{path} should run the migrate step"
        assert contents =~ "CM_MIGRATE_ON_BOOT", "#{path} runs it, so the server must not"
      end
    end

    # One definition of "a release": the image and a laptop run the same script,
    # so what shipped cannot be a build nobody tested.
    test "the image builds the release the way a laptop does" do
      dockerfile = File.read!("Dockerfile")

      assert dockerfile =~ "RUN ./scripts/mix_release.sh"
      refute dockerfile =~ "RUN mix release"
      refute dockerfile =~ "&& mix assets.deploy"
    end

    # A Fly Postgres answers on the private 6PN network, which is IPv6 only; the
    # live manifest has to say so or the release cannot open the connection.
    test "the live Fly manifest asks for an IPv6 socket" do
      assert File.read!("fly.toml") =~ ~s(ECTO_IPV6 = "true")
    end
  end
end
