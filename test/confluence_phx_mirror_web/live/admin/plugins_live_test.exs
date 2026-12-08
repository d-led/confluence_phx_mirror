defmodule ConfluencePhxMirrorWeb.Admin.PluginsLiveTest do
  @moduledoc """
  The playground, driven the way an operator drives it: find a page, write a
  script, read the box.

  What matters is that the box is the *answer*, not a summary of one — the text
  the script produced, and the error a run would have swallowed.
  """

  # Serial: one case loads a plugins folder, and the loaded set is the node's.
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import ConfluencePhxMirror.Fixtures
  import Phoenix.LiveViewTest

  alias ConfluencePhxMirror.{Plugins, TestConfig}

  setup %{conn: conn} do
    admin = user_fixture(%{role: "admin"})
    space = space_fixture(%{key: "DS", name: "Demonstration Space"})

    page_fixture(space, %{
      confluence_id: 131_089,
      title: "Lay out your page",
      body_export: "<h2>Layout</h2><p>one</p>"
    })

    {:ok, conn: Plug.Test.init_test_session(conn, %{"user_id" => admin.id})}
  end

  defp box(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  test "an administrator reaches the screen", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/admin/plugins")

    assert html =~ "Plugins"
    assert has_element?(view, "#find-page")
    assert has_element?(view, "#evaluate-form")
  end

  test "a page id in the search box selects the page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#find-page", q: "131089") |> render_change()

    assert render(view) =~ "Lay out your page"
  end

  test "evaluating a draft shows the input it was given and what it answered", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#find-page", q: "131089") |> render_change()
    view |> form("#evaluate-form", hook: "html", source: "String.upcase(html)") |> render_submit()

    assert box(view, "#playground-input") =~ "<h2>Layout</h2>"
    assert box(view, "#playground-output") == "<H2>LAYOUT</H2><P>ONE</P>"
  end

  test "a script that fails says why, which a run would not", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#find-page", q: "131089") |> render_change()
    view |> form("#evaluate-form", hook: "html", source: "File.cwd!()") |> render_submit()

    assert box(view, "#playground-output") =~ "restricted"
  end

  test "a draft with nothing in it says so instead of running", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#find-page", q: "131089") |> render_change()
    view |> form("#evaluate-form", hook: "html", source: "   ") |> render_submit()

    assert render(view) =~ "no script to run yet"
  end

  test "a page id nobody holds says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#find-page", q: "999999") |> render_change()

    assert render(view) =~ "No page in the mirror answers that"
  end

  test "the macro hook asks for the macro's own name and parameters", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#hook") |> render_change(%{"hook" => "macro"})

    assert has_element?(view, "#macro-name")
    assert has_element?(view, "#macro-attrs")
  end

  test "the script box remembers what was typed", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#source") |> render_change(%{"source" => ~S|String.upcase(html)|})

    assert render(view) =~ "String.upcase(html)"
  end

  test "a script from the folder is read into the box, never into the folder", %{conn: conn} do
    folder = Path.join(System.tmp_dir!(), "cm-play-live-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join([folder, "acme", "html"]))
    path = Path.join([folder, "acme", "html", "mark.exs"])
    File.write!(path, ~S|String.replace(html, "one", "two")|)

    TestConfig.put(:plugins_dir, folder)
    Plugins.load()
    on_exit(fn -> Plugins.load("/nonexistent/cm-plugins") end)

    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#plugin-scripts button") |> render_click()

    assert render(view) =~ "String.replace(html"
    assert File.read!(path) == ~S|String.replace(html, "one", "two")|
  end

  test "a script that is no longer in the folder says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> render_hook("load_script", %{"path" => "/nowhere/gone.exs"})

    assert render(view) =~ "no longer in the folder"
  end

  test "the folder is read again on request", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#reload-plugins") |> render_click()

    assert render(view) =~ "read again"
  end

  test "evaluating without a page asks for one instead of running", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view
    |> form("#evaluate-form", hook: "html", source: ~S|String.upcase(html)|)
    |> render_submit()

    assert render(view) =~ "Pick a page first"
    refute has_element?(view, "#playground-result")
  end
end
