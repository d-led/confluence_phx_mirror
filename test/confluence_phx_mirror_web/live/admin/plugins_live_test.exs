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
  alias ConfluencePhxMirror.Plugins.Playground

  setup %{conn: conn} do
    admin = user_fixture(%{role: "admin"})
    space = space_fixture(%{key: "DS", name: "Demonstration Space"})

    page_fixture(space, %{
      confluence_id: 131_089,
      title: "Lay out your page",
      body_export: "<h2>Layout</h2><p>one</p>"
    })

    # The loaded set is the node's, and the folder it is read from is the
    # operator's own — case here that wants scripts loads the folder it wrote.
    Plugins.load("/nonexistent/cm-plugins")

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
    assert has_element?(view, "#page-picker-form")
    assert has_element?(view, "#evaluate-form")
  end

  test "typing narrows the list and confirming takes the page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    # Typing alone changes nothing: the playground is still pointed at no page.
    view |> form("#page-picker-form", q: "131089") |> render_change()
    refute render(view) =~ "id 131089"

    # Confirming — Enter in the find box — takes the only match.
    view |> form("#page-picker-form", q: "131089") |> render_submit()

    assert render(view) =~ "id 131089"
  end

  test "a listed page is taken by clicking it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "Lay out") |> render_change()
    view |> element("#page-picker-option-0") |> render_click()

    assert render(view) =~ "Lay out your page"
  end

  test "evaluating a draft shows the input it was given and what it answered", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "131089") |> render_submit()
    view |> form("#evaluate-form", hook: "html", source: "String.upcase(html)") |> render_submit()

    assert box(view, "#playground-input") =~ "<h2>Layout</h2>"
    assert box(view, "#playground-output") == "<H2>LAYOUT</H2><P>ONE</P>"
  end

  test "a script that fails says why, which a run would not", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "131089") |> render_submit()
    view |> form("#evaluate-form", hook: "html", source: "File.cwd!()") |> render_submit()

    assert box(view, "#playground-output") =~ "restricted"
  end

  test "a draft with nothing in it says so instead of running", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "131089") |> render_submit()
    view |> form("#evaluate-form", hook: "html", source: "   ") |> render_submit()

    assert render(view) =~ "no script to run yet"
  end

  test "a page id nobody holds says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "999999") |> render_submit()

    assert render(view) =~ "No page in the mirror answers that"
  end

  test "the macro hook asks for the macro's own name and parameters", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#hook") |> render_change(%{"hook" => "macro"})

    assert has_element?(view, "#macro-name")
    assert has_element?(view, "#macro-attrs")
  end

  # What is typed stays typed: the name and the parameters are what the next run
  # is about, and a box that forgets them between two keystrokes is a box the
  # operator fills in twice.
  test "the macro's name and parameters stay in the box they were typed in", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#hook") |> render_change(%{"hook" => "macro"})

    # Each box sends its own change; neither one clears the other.
    view |> element("#macro-name") |> render_change(%{"macro_name" => "toc"})
    view |> element("#macro-attrs") |> render_change(%{"macro_attrs" => ~s({"depth": 2})})

    assert has_element?(view, "#macro-name[value='toc']")
    assert render(view) =~ ~s({&quot;depth&quot;: 2})
  end

  # The parameters are JSON because that is how a page's macro parameters are
  # stored; text that is not JSON is empty parameters, not a crash.
  test "parameters that are not JSON are run as no parameters at all", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "131089") |> render_submit()
    view |> element("#hook") |> render_change(%{"hook" => "macro"})

    html =
      view
      |> form("#evaluate-form",
        hook: "macro",
        macro_name: "toc",
        macro_attrs: "depth two",
        source: "inspect(macro)"
      )
      |> render_submit()

    assert html =~ "toc"
  end

  test "the draft box starts with a log-and-pass script, and switching hook swaps it until it is edited",
       %{
         conn: conn
       } do
    {:ok, view, html} = live(conn, ~p"/admin/plugins")

    # Something to run, not an empty box — and one that only logs, so the first
    # run shows the input and changes nothing on the page.
    assert box(view, "#source") == Playground.starter("html")
    assert html =~ "Starting from the log-and-pass-through script"

    view |> element("#hook") |> render_change(%{"hook" => "markdown"})
    assert box(view, "#source") == Playground.starter("markdown")

    # Once somebody types, the text is theirs and a hook change leaves it alone.
    view |> element("#source") |> render_change(%{"source" => "markdown"})
    view |> element("#hook") |> render_change(%{"hook" => "html"})

    assert box(view, "#source") == "markdown"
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
    # Its own folder: the click re-reads the deployment's, and a case here that
    # read the operator's own would pass on one machine and fail on the next.
    folder = scratch_folder("cm-reload")
    File.mkdir_p!(Path.join([folder, "acme", "html"]))
    File.write!(Path.join([folder, "acme", "html", "mark.exs"]), ~S|String.upcase(html)|)
    on_exit(fn -> File.rm_rf!(folder) end)

    TestConfig.put(:plugins_dir, folder)

    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> element("#reload-plugins") |> render_click()

    assert render(view) =~ "read again"
    assert has_element?(view, "#plugin-scripts")
  end

  test "the page says what a script may do, from what the sandbox enforces", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    assert has_element?(view, "#plugin-help")
    help = view |> element("#plugin-help") |> render()

    # Allowed modules and refused ones come from the allowlist, not from prose.
    assert help =~ "Floki"
    assert help =~ "File"
    assert help =~ "2000 ms"
    assert help =~ "goes on unchanged"
  end

  test "the stub button belongs to a copy that owns its folder", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    # The suite runs as a hosted copy would: it reads the folder, never writes it.
    refute has_element?(view, "#generate-stubs")
    assert render(view) =~ "This instance does not write into that folder"

    TestConfig.put(:local_files, true)

    # Its own folder:
    #   * random, because `System.unique_integer/1` hands the same number to a
    #     later run of this suite, and a folder an earlier run left behind made
    #     the press find its own stubs "already in" — the other sentence, and
    #     the whole of this test going red twice on green commits;
    #   * and removed again, so it cannot become that leftover.
    folder = scratch_folder("cm-stub-live")
    on_exit(fn -> File.rm_rf!(folder) end)

    TestConfig.put(:plugins_dir, folder)

    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    assert has_element?(view, "#generate-stubs")
    view |> element("#generate-stubs") |> render_click()

    assert render(view) =~ "example script(s) under"
    assert File.dir?(Path.join(folder, "example")), "the press wrote the stubs nowhere"

    # The press re-reads the folder, so the stubs it wrote are the scripts loaded
    # now — and the loaded set is the node's, not this file's.
    on_exit(fn -> Plugins.load("/nonexistent/cm-plugins") end)
  end

  test "the help panel finds a function by name", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#function-search", query: "find") |> render_change()

    results = view |> element("#function-results") |> render()

    assert results =~ "Floki.find"
  end

  test "a function opens its own documentation, not just its name", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#function-search", query: "floki.attr") |> render_change()
    view |> element("#function-results button", "Floki.attr/4") |> render_click()

    modal = view |> element("#function-doc") |> render()

    assert modal =~ "attr(html_elem_tuple, selector, attribute_name, mutation)"
    assert modal =~ "Changes the attribute values of the elements"
    # The Markdown is rendered, not printed: no heading hashes, no fences.
    refute modal =~ "## "
    refute modal =~ "```"

    view |> element("#close-function-doc") |> render_click()

    refute has_element?(view, "#function-doc")
  end

  test "the help is also served as data for a client that has to ask", %{conn: conn} do
    # The desktop window and any generator read this instead of the screen.
    document =
      conn
      |> get(~p"/admin/plugins/help.json?q=floki")
      |> json_response(200)

    assert [%{"name" => "html"} | _] = document["hooks"]
    assert "Floki" in document["allowed_modules"]
    assert "File" in document["refused_modules"]
    assert document["budgets"]["timeout_ms"] == 2000
    assert Enum.any?(document["functions"], &(&1 =~ "Floki.find"))
  end

  test "an answer is shown as text, whatever markup it contains", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view |> form("#page-picker-form", q: "131089") |> render_submit()

    view
    |> form("#evaluate-form", hook: "html", source: ~S|"<script>alert(1)</script>"|)
    |> render_submit()

    box = view |> element("#playground-output") |> render()

    # The characters reach the reader — as text. Nothing in the box is a tag.
    refute box =~ "<script"
    assert box |> LazyHTML.from_fragment() |> LazyHTML.text() =~ "<script>alert(1)</script>"
  end

  test "evaluating without a page asks for one instead of running", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/plugins")

    view
    |> form("#evaluate-form", hook: "html", source: ~S|String.upcase(html)|)
    |> render_submit()

    assert render(view) =~ "Pick a page first"
    refute has_element?(view, "#playground-result")
  end

  # A folder of this run's own. `System.unique_integer/1` is not enough: a later
  # run of the suite is handed the same numbers, so a folder an earlier run left
  # in the temp directory comes back as this run's — and the stub press then finds
  # the files it was about to write already there.
  defp scratch_folder(prefix) do
    suffix = :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)

    Path.join(System.tmp_dir!(), "#{prefix}-#{suffix}")
  end
end
