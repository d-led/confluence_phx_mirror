defmodule ConfluencePhxMirror.Mirror.SpacesByLastSyncTest do
  @moduledoc """
  The mirrored list: which spaces it shows, and what it says they hold.

  Which spaces appear is a rule, not a side effect of a join — a space holds a
  live page, or the mirror has read no page into it yet. Everything the list says
  about a space is counted over live pages, because a page in the trash is a page
  the mirror no longer serves.
  """
  use ConfluencePhxMirror.DataCase, async: false

  @moduletag :empty_mirror

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Trash

  describe "the mirrored list" do
    test "counts the pages a space still serves" do
      space = space_fixture(%{key: "COUNTED"})
      _live = page_fixture(space)
      trashed = page_fixture(space)

      {:ok, _} = Trash.trash_page(Audit.system_actor(), trashed, space)

      assert [{"COUNTED", _name, _synced_at, 1}] = Mirror.spaces_by_last_sync(10)
    end

    test "leaves out a space whose every page is in the trash" do
      space = space_fixture(%{key: "EMPTIED"})
      page = page_fixture(space)

      {:ok, _} = Trash.trash_page(Audit.system_actor(), page, space)

      assert Mirror.spaces_by_last_sync(10) == []
      assert Mirror.count_mirrored_spaces() == 0
    end

    test "lists a space no page has been read into yet, holding none" do
      space_fixture(%{key: "WAITING"})

      assert [{"WAITING", _name, _synced_at, 0}] = Mirror.spaces_by_last_sync(10)
    end

    test "counts the spaces that hold a live page, not the spaces it holds" do
      live = space_fixture(%{key: "LIVE"})
      _page = page_fixture(live)
      space_fixture(%{key: "WAITING"})

      assert Mirror.count_mirrored_spaces() == 1
      assert ["LIVE", "WAITING"] = keys(Mirror.spaces_by_last_sync(10))
    end
  end

  defp keys(spaces), do: spaces |> Enum.map(&elem(&1, 0)) |> Enum.sort()
end
