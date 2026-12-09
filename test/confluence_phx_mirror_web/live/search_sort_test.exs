defmodule ConfluencePhxMirrorWeb.Live.SearchSortTest do
  @moduledoc """
  The sort control is a menu this tool draws, not the operating system's popup:
  the address is still what a reader shares, and the menu closes behind the pick
  it made.
  """

  use ConfluencePhxMirrorWeb.ConnCase, async: false

  @moduletag :empty_mirror

  import Phoenix.LiveViewTest

  test "picking a sort re-runs the search with it in the address", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/search")

    view |> element("#sort-filter > button") |> render_click()

    assert has_element?(view, "#sort-filter-menu[role='listbox']")
    # The button says what is in force, and the menu marks it.
    assert view |> element("#sort-filter > button") |> render() =~ "Best match"
    assert has_element?(view, "#sort-filter-menu li[aria-selected='true']", "Best match")

    view
    |> element("button[phx-click='set_sort'][phx-value-value='oldest']")
    |> render_click()

    assert_patch(view, ~p"/search?sort=oldest")
    refute has_element?(view, "#sort-filter-menu")
    assert has_element?(view, "#sort-filter > button", "Oldest first")
  end
end
