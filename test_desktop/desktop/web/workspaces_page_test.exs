defmodule ConfluencePhxMirror.Desktop.Web.WorkspacesPageTest do
  @moduledoc """
  The library, on the two screens a person uses to move between workspaces.

  The connection form is where another site is added, and it is also where the
  ones this machine already holds are listed — retyping the address of a wiki the
  tool already mirrors is how a second catalogue of it appears. The home screen
  names the open workspace, because a window that never says which of several
  catalogues it is reading is a window a person has to guess at.
  """

  use ExUnit.Case, async: false

  import Plug.Test

  alias ConfluencePhxMirror.Desktop.Credentials.Memory
  alias ConfluencePhxMirror.Desktop.Workspaces
  alias ConfluencePhxMirror.Desktop.Web.{Page, Tool}

  @one "https://one.example.com"
  @two "https://two.example.com"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-page-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous_home = Application.get_env(:confluence_phx_mirror, :workspace_home)
    previous_store = Application.get_env(:confluence_phx_mirror, :desktop_credentials)
    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)

    on_exit(fn ->
      restore(:workspace_home, previous_home)
      restore(:desktop_credentials, previous_store)
      File.rm_rf!(home)
    end)

    %{home: home}
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  defp record(site) do
    {:ok, workspace} = Workspaces.place(site)

    File.write!(
      Workspaces.settings_file(workspace.root),
      JSON.encode_to_iodata!(%{"site" => site})
    )

    workspace
  end

  test "the connection screen lists the workspaces this machine holds" do
    one = record(@one)
    record(@two)

    html = Page.setup()

    assert html =~ ~s(<h2>Workspaces on this machine</h2>)
    assert html =~ "one.example.com"
    assert html =~ "two.example.com"

    # The open one is marked rather than offered as a button that would do
    # nothing; the other one is one press away.
    assert html =~ ~s(<span class="current">open</span>)
    assert html =~ ~s(action="/__tool/switch")
    assert html =~ ~s(name="workspace" value="#{one.slug}")
    assert html =~ ">Open</button>"
  end

  test "the form's folder field is a name in the library, not a path" do
    record(@one)

    html = Page.setup()

    assert html =~ ~s(<input name="workspace")
    refute html =~ ~s(<input name="root")
    assert html =~ Workspaces.home()
  end

  test "the home screen names the open workspace" do
    record(@one)
    record(@two)

    html = Page.home()

    assert html =~ "Workspace <strong>two.example.com</strong>"
    assert html =~ "2 workspaces"
    assert html =~ ~s(href="/__tool/setup")
  end

  test "a workspace still in the library folder is offered the move, and one in a folder is not",
       %{home: home} do
    # The layout before the library: the record and the catalogue in the library
    # itself.
    File.write!(Path.join(home, "settings.json"), JSON.encode_to_iodata!(%{"site" => @one}))

    shared = Page.home()
    assert shared =~ "keeps its files in the library folder itself"
    assert shared =~ ~s(action="/__tool/separate")
    assert shared =~ Path.join(home, "one.example.com")

    {:ok, _moved} = Workspaces.move("one.example.com")

    refute Page.home() =~ "keeps its files in the library folder itself"
  end

  test "opening the workspace that is already open is a redirect, not a reload of the catalogue" do
    record(@one)
    two = record(@two)

    conn = Tool.call(open(two.slug), [])

    assert conn.status == 303
    assert Plug.Conn.get_resp_header(conn, "location") == ["/__tool/setup"]
    assert Workspaces.current() == two.slug
  end

  test "opening a workspace nobody recorded says so instead of inventing one" do
    record(@one)

    conn = Tool.call(open("nowhere.example.com"), [])

    assert conn.status == 404
    assert conn.resp_body =~ "not in the library any more"
    assert Workspaces.current() == "one.example.com"
  end

  defp open(slug) do
    "POST"
    |> conn("/__tool/switch", "workspace=#{URI.encode_www_form(slug)}")
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
  end

  # Saving the connection is about a site whose spaces nobody has chosen yet, so
  # the screen after it is the chooser. A workspace already connected used to
  # land on the mirror instead — a catalogue this save had not touched.
  test "saving the connection opens the spaces to choose, not the mirror" do
    record(@one)

    params = [site: @one, edition: "cloud", auth_mode: "token", secret: "a-token"]

    conn =
      "POST"
      |> conn("/__tool/setup", URI.encode_query(params))
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> Tool.call([])

    assert conn.status == 303
    assert Plug.Conn.get_resp_header(conn, "location") == ["/__tool/spaces"]
  end
end
