defmodule ConfluencePhxMirror.Desktop.SeparationTest do
  @moduledoc """
  Moving a workspace out of the library folder, with the tool running.

  This is the one operation that renames files under a live catalogue: the
  connection and the job runner are stopped for the rename, and the whole point of
  the ordering is that they come back. An earlier version migrated the new folder
  while the connection was still down, so the tool that came back had no database
  — every screen an error, Oban retrying once a second — and the window went
  blank. Only a running tree shows that, which is why this case starts one.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop
  alias ConfluencePhxMirror.Desktop.{Settings, Workspaces}

  setup do
    home = Path.join(System.tmp_dir!(), "cm-separate-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous =
      for key <- [:workspace_home, :desktop_credentials],
          do: {key, Application.get_env(:confluence_phx_mirror, key)}

    # The layout before the library: the record and the catalogue in the library
    # folder itself, and one workspace whose root *is* the library. No site in it,
    # so the source stays the bundled sample and this case never asks a network
    # anything.
    File.write!(Path.join(home, "settings.json"), JSON.encode_to_iodata!(%{"site" => nil}))

    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Desktop.Credentials.Memory)

    on_exit(fn ->
      Application.stop(:confluence_phx_mirror)

      for {key, value} <- previous, do: restore(key, value)

      File.rm_rf!(home)
    end)

    %{home: home}
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  test "the catalogue is a working database again after it moves", %{home: home} do
    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)

    # The layout before the library: the catalogue in the library folder itself.
    assert Settings.root() == home
    assert pages() == 0

    assert :ok = Settings.separate("workspace")

    assert Settings.root() == Path.join(home, "workspace")
    assert File.exists?(Path.join([home, "workspace", "catalogue.db"]))
    refute File.exists?(Path.join(home, "catalogue.db"))

    # The point: the connection came back, on the moved file.
    assert pages() == 0
    assert jobs_running?()
  end

  test "a move that cannot happen leaves the tool on the catalogue it had", %{home: home} do
    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)

    # A folder that already holds a workspace: the move refuses rather than
    # merging two catalogues.
    File.mkdir_p!(Path.join(home, "workspace"))
    File.write!(Workspaces.settings_file(Path.join(home, "workspace")), "{}")

    assert {:error, {:folder_taken, _path}} = Settings.separate("workspace")

    assert Settings.root() == home
    assert pages() == 0
    assert jobs_running?()
  end

  defp pages do
    %{rows: [[count]]} = ConfluencePhxMirror.Repo.query!("select count(*) from pages")
    count
  end

  # The job runner is a child of the tool's tree, not a globally named process
  # forever: what a move has to leave behind is a live child, not a name.
  defp jobs_running? do
    Enum.any?(Supervisor.which_children(Desktop.Supervisor), fn
      {Oban, pid, _type, _modules} when is_pid(pid) -> Process.alive?(pid)
      _child -> false
    end)
  end
end
