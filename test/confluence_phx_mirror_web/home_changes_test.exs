defmodule ConfluencePhxMirrorWeb.HomeChangesTest do
  @moduledoc """
  The home page answers "what changed?" — a window of the newest changes, each
  saying what happened, who did it and where, with the whole feed one click
  away. It never ships the feed itself.
  """
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  @moduletag :empty_mirror

  import ConfluencePhxMirror.Fixtures

  test "says what happened to each change, and who", %{conn: conn} do
    space = space_fixture(%{key: "CHG", name: "Changes"})

    page_fixture(space, %{
      title: "Brand new",
      confluence_id: 93_001,
      version_number: 1,
      author_name: "Ada",
      external_updated_at: ~U[2026-10-23 10:00:00Z]
    })

    page_fixture(space, %{
      title: "Edited twice",
      confluence_id: 93_002,
      version_number: 3,
      author_name: "Grace",
      external_updated_at: ~U[2026-10-23 11:00:00Z]
    })

    html = conn |> get(~p"/") |> html_response(200)
    document = LazyHTML.from_fragment(html)

    assert LazyHTML.query(document, "h2") |> LazyHTML.text() =~ "Latest changes"
    assert html =~ "See all changes"

    rows = LazyHTML.query(document, "#latest-changes li") |> LazyHTML.text()
    assert rows =~ "Brand new"
    assert rows =~ "created"
    assert rows =~ "Edited twice"
    assert rows =~ "updated"
    assert rows =~ "Changes · Ada"
    assert rows =~ "Changes · Grace"
  end

  test "shows a window, not the feed", %{conn: conn} do
    space = space_fixture(%{key: "MANY"})

    for n <- 1..12 do
      page_fixture(space, %{
        title: "Change #{n}",
        confluence_id: 93_100 + n,
        external_updated_at: DateTime.add(~U[2026-10-01 00:00:00Z], n, :hour)
      })
    end

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(document, "#latest-changes li")) == 8
    assert LazyHTML.query(document, "#latest-changes li") |> LazyHTML.text() =~ "Change 12"
  end

  # A card is read across the mirror, so its link is built from the row's own
  # space: a link built for one space would name a page another space does not
  # have. What a card draws is a projection of the page row, and this is what
  # holds the space in it.
  test "each change links into its own space", %{conn: conn} do
    eng = space_fixture(%{key: "ENGX", name: "Engineering"})
    ops = space_fixture(%{key: "OPSX", name: "Operations"})

    page_fixture(eng, %{
      title: "Engine notes",
      confluence_id: 93_201,
      external_updated_at: ~U[2026-10-23 10:00:00Z]
    })

    page_fixture(ops, %{
      title: "Ops notes",
      confluence_id: 93_202,
      external_updated_at: ~U[2026-10-23 11:00:00Z]
    })

    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_fragment()

    hrefs =
      document
      |> LazyHTML.query("#latest-changes a[href*='/pages/']")
      |> LazyHTML.attribute("href")

    assert Enum.any?(hrefs, &String.starts_with?(&1, "/spaces/ENGX/pages/93201"))
    assert Enum.any?(hrefs, &String.starts_with?(&1, "/spaces/OPSX/pages/93202"))
  end
end
