defmodule ConfluencePhxMirrorWeb.Live.SearchAdvancedTest do
  @moduledoc """
  Advanced search is a panel of widgets, and each of them narrows or widens the
  result list the way a reader expects — then everything ends up in the URL so a
  search can be shared.
  """
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ConfluencePhxMirror.Fixtures

  setup do
    demo_snapshot!()
    :ok
  end

  test "the panel is closed until it is asked for", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    refute has_element?(view, "#advanced-search")

    html = view |> element("#advanced-toggle") |> render_click()

    assert html =~ "Hide filters"
    assert has_element?(view, "#advanced-search")
  end

  test "the panel stays open while the reader types in one of its fields", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    view
    |> open_panel()
    |> form("#advanced-search", search: %{"any" => "runbook"})
    |> render_change()

    assert_patch(view, "/search?any=runbook")
    assert has_element?(view, "#advanced-search")
    assert has_element?(view, "#advanced-search input[name='search[any]'][value='runbook']")
  end

  test "an exact phrase narrows the results to the sentence it searches for", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    html =
      view
      |> open_panel()
      |> form("#advanced-search", search: %{"phrase" => "token bucket"})
      |> render_change()

    assert_patch(view, "/search?phrase=token+bucket")
    assert html =~ "Phrase: token bucket"
  end

  test "a word to exclude removes the pages that mention it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search?q=rate")

    view
    |> open_panel()
    |> form("#advanced-search", search: %{"none" => "pipeline"})
    |> render_change()

    assert_patch(view, "/search?none=pipeline&q=rate")
  end

  test "a space picked in the bar narrows the search to it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    view
    |> open_menu("#space-filter")
    |> element("#space-filter button[phx-value-space='ENG']")
    |> render_click()

    assert_patch(view, "/search?space=ENG")
    assert has_element?(view, "#space-filter", "Engineering Handbook")
  end

  # A reader opens a filter before picking from it.
  defp open_menu(view, id) do
    view |> element("#{id} > button") |> render_click()
    view
  end

  defp open_panel(view) do
    view |> element("#advanced-toggle") |> render_click()
    view
  end

  test "a shared link opens the panel with its filters visible", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/search?spaces=ENG&creator=Jane+Doe&sort=newest")

    assert has_element?(view, "#advanced-search")
    assert html =~ "Spaces: ENG"
    assert html =~ "By: Jane Doe"
    assert html =~ "Sort: newest first"
  end

  test "sorting by recency is applied to the results", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search?q=architecture")

    view |> open_menu("#sort-filter")
    view |> element("button[phx-click='set_sort'][phx-value-value='oldest']") |> render_click()

    assert_patch(view, "/search?q=architecture&sort=oldest")
  end

  test "a shared link names the contributor it filters by", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search?creator=Jane+Doe")

    assert has_element?(view, "#creator-filter > button", "Jane Doe")

    view |> open_menu("#creator-filter")
    assert has_element?(view, "#creator-filter button[phx-value-creator='Jane Doe']")
  end

  # A search nobody has typed into yet offers the last few pages that moved, and
  # each has to link into its own space: the list is read across the mirror, so a
  # link built for one space names a page another space does not have.
  test "the recently updated pages link into their own spaces", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    hrefs =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a[href*='/pages/']")
      |> LazyHTML.attribute("href")

    assert Enum.any?(hrefs, &String.starts_with?(&1, "/spaces/ENG/pages/"))
    assert Enum.any?(hrefs, &String.starts_with?(&1, "/spaces/PROD/pages/"))
  end
end
