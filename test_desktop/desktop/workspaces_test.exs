defmodule ConfluencePhxMirror.Desktop.WorkspacesTest do
  @moduledoc """
  One machine, several sites.

  The tool used to mean one site: the catalogue sat directly in its data folder,
  and mirroring another wiki meant losing the first. A library is one folder with
  one workspace folder per site in it, and these cases are about the two things
  that can go wrong with that — a second site with nowhere to go, and an older
  workspace whose files are still in the library itself.

  The library is a temporary folder: a case here that wrote the real one would be
  a case about somebody's machine.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop.{Settings, Workspaces}

  @one "https://one.example.com"
  @two "https://two.example.com"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-library-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous = Application.get_env(:confluence_phx_mirror, :workspace_home)
    Application.put_env(:confluence_phx_mirror, :workspace_home, home)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:confluence_phx_mirror, :workspace_home, previous),
        else: Application.delete_env(:confluence_phx_mirror, :workspace_home)

      File.rm_rf!(home)
    end)

    %{home: home}
  end

  # A workspace as the tool leaves it: a folder, and the record inside it that
  # says which site it mirrors.
  defp record(site, attrs \\ %{}) do
    {:ok, workspace} = Workspaces.place(site, attrs)
    write_record(workspace.root, site)
    workspace
  end

  defp write_record(root, site) do
    File.mkdir_p!(root)
    File.write!(Workspaces.settings_file(root), JSON.encode_to_iodata!(%{"site" => site}))
  end

  test "a second site gets a folder of its own, and the first keeps its own", %{home: home} do
    first = record(@one)
    second = record(@two)

    assert first.slug == "one.example.com"
    assert second.slug == "two.example.com"
    assert File.dir?(Path.join(home, "one.example.com"))
    assert File.dir?(Path.join(home, "two.example.com"))

    # Opening the second one moved the window, not the files.
    assert Workspaces.current() == second.slug
    assert Workspaces.root() == Path.join(home, "two.example.com")
    assert Settings.site() == @two
  end

  test "opening the first again reads the site its own folder records" do
    first = record(@one)
    record(@two)

    assert {:ok, _workspace} = Workspaces.switch(first.slug)

    assert Settings.site() == @one
    assert Settings.root() == first.root
    assert Enum.count(Workspaces.list(), & &1.current?) == 1
  end

  test "a site that already has a workspace is opened, not mirrored twice" do
    first = record(@one)
    record(@two)

    {:ok, again} = Workspaces.place("https://one.example.com/")

    assert again.slug == first.slug
    assert Workspaces.current() == first.slug
    assert length(Workspaces.list()) == 2
  end

  test "two sites that spell the same folder name keep both" do
    one = record("http://localhost:8090")
    two = record("http://localhost:8091")

    assert one.slug == "localhost-8090"
    assert two.slug == "localhost-8091"
  end

  test "a name a person typed names the folder, and a taken one gets a suffix", %{home: home} do
    first = record(@one, %{workspace: "Intranet"})

    assert first.slug == "intranet"
    assert Path.basename(first.root) == "intranet"

    second = record(@two, %{workspace: "intranet"})

    assert File.dir?(Path.join(home, "intranet"))
    assert second.root == Path.join(home, "intranet-2")
  end

  describe "a name cannot leave the library" do
    # Every one of these is a name a form can carry. None may become a path
    # outside the library, and none may reach the library's own record.
    for name <- ["..", "../escape", "a/b", "/etc/passwd", ".hidden", "con", "workspaces.json"] do
      test "#{inspect(name)} becomes a folder inside the library", %{home: home} do
        {:ok, workspace} = Workspaces.place(@one, %{"workspace" => unquote(name)})

        assert Path.dirname(workspace.root) == home,
               "#{inspect(unquote(name))} put the workspace at #{workspace.root}"

        assert File.dir?(workspace.root)
        refute File.exists?(Path.join(home, "../escape"))
        assert File.exists?(Workspaces.record_file())
        assert Workspaces.record_file() |> File.read!() |> JSON.decode!() |> Map.has_key?("workspaces")
      end
    end

    test "a path in the form is not a folder", %{home: home} do
      # The form has no path field; one posted by hand must not choose one.
      {:ok, workspace} = Workspaces.place(@one, %{"root" => "/tmp/cm-elsewhere"})

      assert Path.dirname(workspace.root) == home
      refute File.exists?("/tmp/cm-elsewhere")
    end
  end

  test "opening a workspace nobody recorded is refused rather than invented" do
    record(@one)

    assert {:error, :unknown_workspace} = Workspaces.switch("nowhere.example.com")
    assert Workspaces.current() == "one.example.com"
  end

  describe "the workspace this tool had before the library" do
    test "is one of the library's, in the folder it has always been in", %{home: home} do
      write_record(home, @one)

      assert [workspace] = Workspaces.list()
      assert workspace.current?
      assert workspace.shared?
      assert workspace.root == home

      # The same catalogue, read through the same record: nothing moved and
      # nothing was rewritten.
      assert Settings.site() == @one
      assert Settings.file() == Path.join(home, "settings.json")
    end

    test "moves into a folder of its own on one press, and cannot move twice", %{home: home} do
      write_record(home, @one)
      File.write!(Path.join(home, "catalogue.db"), "the catalogue")
      File.mkdir_p!(Path.join(home, "blobs"))

      assert {:ok, moved} = Workspaces.move("one.example.com")

      assert moved.root == Path.join(home, "one.example.com")
      refute moved.shared?

      assert File.read!(Path.join([home, "one.example.com", "catalogue.db"])) == "the catalogue"
      assert File.dir?(Path.join([home, "one.example.com", "blobs"]))
      refute File.exists?(Path.join(home, "catalogue.db"))

      # The record moved with the files, so the workspace still knows its site.
      assert Settings.site() == @one
      assert {:error, :not_shared} = Workspaces.move("one.example.com")
    end

    test "refuses to move onto a folder that already holds a workspace", %{home: home} do
      write_record(home, @one)
      write_record(Path.join(home, "one.example.com"), @two)

      assert {:error, {:folder_taken, _path}} = Workspaces.move("one.example.com")
      assert File.exists?(Path.join(home, "settings.json"))
    end
  end

  test "the port belongs to the machine, not to a workspace", %{home: home} do
    record(@one, %{workspace: "one"})
    record(@two, %{workspace: "two"})

    :ok = Workspaces.put_port(43_222)

    assert Workspaces.port() == 43_222
    assert Workspaces.switch("one") |> elem(0) == :ok
    assert Workspaces.port() == 43_222
    assert File.exists?(Path.join(home, "workspaces.json"))
  end
end
