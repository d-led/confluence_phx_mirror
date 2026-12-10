defmodule ConfluencePhxMirrorWeb.LayoutLinksTest do
  @moduledoc """
  A link asks for a LiveView navigation only when the page it names is one.

  `navigate` at a controller page makes LiveView give up and reload the window
  anyway ("navigate event to … failed because the URL does not point to a
  LiveView"), so one press costs a warning and a decision it could not take.
  In the desktop window the URL in that warning is the sidecar's own address,
  which reads like the tool reaching for the wrong server.
  """

  use ConfluencePhxMirrorWeb.ConnCase, async: true

  import ConfluencePhxMirror.Fixtures
  import Phoenix.LiveViewTest

  test "the brand goes home as an ordinary link", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spaces")

    assert has_element?(view, ~s(a[href="/"]))
    refute has_element?(view, ~s(a[href="/"][data-phx-link]))
  end

  test "a page that is not a LiveView is not navigated to as one", %{conn: conn} do
    space = space_fixture(%{name: "Handbook"})

    {:ok, view, _html} = live(conn, ~p"/spaces/#{space.key}/pages")

    # A space and the mirror's own pages are controller renders; the catalogs,
    # the search and the admin screens are LiveViews.
    refute has_element?(view, ~s(a[href="/spaces/#{space.key}"][data-phx-link]))
    refute has_element?(view, ~s(a[href="/recent"][data-phx-link]))
    refute has_element?(view, ~s(a[href="/mcp"][data-phx-link]))
  end
end
