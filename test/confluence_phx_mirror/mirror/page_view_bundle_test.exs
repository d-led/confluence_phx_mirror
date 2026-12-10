defmodule ConfluencePhxMirror.Mirror.PageViewBundleTest do
  @moduledoc """
  Everything a page view draws around one page, read once.

  A page view asks nine questions about the same page — ancestors, children and
  their count, files, comments, links in and out, the sidebar branch — and every
  one of them is a round trip. The bundle is what they cost together, kept while
  it is still the same answer for everybody.
  """

  use ConfluencePhxMirror.DataCase, async: false

  @moduletag :empty_mirror

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.QueryCounter
  alias ConfluencePhxMirror.Repo

  setup do
    space = space_fixture()
    page = space |> page_fixture(%{title: "Bundle"}) |> Repo.preload(:space)
    {:ok, space: space, page: page}
  end

  test "a bundle is read once and answered from memory after that", %{page: page} do
    first = QueryCounter.count(fn -> Mirror.page_view_bundle(page, viewer: :everyone) end)
    second = QueryCounter.count(fn -> Mirror.page_view_bundle(page, viewer: :everyone) end)

    assert first > 1
    # The version it is kept against is one statement of its own.
    assert second == 1
  end

  test "one reader's bundle is not another's", %{page: page} do
    narrow = fn query -> query end

    for viewer <- [{:reader, ["a@example.com"]}, {:reader, ["b@example.com"]}] do
      assert QueryCounter.count(fn ->
               Mirror.page_view_bundle(page, filter: narrow, viewer: viewer)
             end) > 1
    end
  end

  test "a page written to is a page whose bundle is read again", %{space: space, page: page} do
    Mirror.page_view_bundle(page, viewer: :everyone)

    page_fixture(space, %{title: "A page that arrives"})

    assert QueryCounter.count(fn -> Mirror.page_view_bundle(page, viewer: :everyone) end) > 1
  end

  test "a permission written to drops the bundles too", %{page: page} do
    Mirror.page_view_bundle(page, viewer: :everyone)

    Mirror.replace_page_restrictions(page, [%{subject_type: "user", subject_key: "acc-42"}])

    assert QueryCounter.count(fn -> Mirror.page_view_bundle(page, viewer: :everyone) end) > 1
  end

  test "the bundle is the page's own ancestors, children and links", %{space: space, page: page} do
    child = page_fixture(space, %{title: "Child", parent_id: page.id})
    bundle = Mirror.page_view_bundle(page)
    assert %{breadcrumbs: breadcrumbs, children: children, child_count: 1, tree: tree} = bundle
    assert Enum.any?(breadcrumbs, &(&1.title == space.name))
    assert Enum.map(children, & &1.id) == [child.id]
    assert %{nodes: nodes} = tree
    assert Enum.any?(nodes, &(&1.page.id == page.id))
  end
end
