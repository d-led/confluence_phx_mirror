defmodule ConfluencePhxMirror.Mirror.Search.FiltersTest do
  @moduledoc """
  The "updated" filter, which is a menu a reader picks from: a named day, a
  number of days back, or a date typed by hand.

  The filter is a private function, so these go through the query the reader's
  screen actually sends.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.Search.Filters

  describe "the filters a request names" do
    test "none at all is an answer, not an empty result" do
      assert Mirror.search_request(%{}) == :nothing
      assert Mirror.search_request(%{"q" => "   ", "sort" => "newest"}) == :nothing
    end

    test "a text box alone names a search" do
      assert Mirror.search_request(%{"q" => " rate limit "}) == {:ok, %{"q" => "rate limit"}}
    end

    test "a field filter alone names a search" do
      assert Mirror.search_request(%{"space" => "DS"}) == {:ok, %{"space" => "DS"}}
    end
  end

  describe "the updated filter" do
    test "today means since this morning" do
      assert cql(%{"updated" => "today"}) == ~s(lastmodified > "#{today()}")
    end

    test "yesterday means since the day before" do
      assert cql(%{"updated" => "yesterday"}) == ~s(lastmodified > "#{days_ago(1)}")
    end

    test "a number of days is counted back from today" do
      assert cql(%{"updated" => "7d"}) == ~s(lastmodified > "#{days_ago(7)}")
    end

    test "a date is taken as it is" do
      assert cql(%{"updated" => "2026-01-31"}) == ~s(lastmodified > "2026-01-31")
    end

    test "a menu option the mirror does not know adds no date filter" do
      assert cql(%{"q" => "rate limit", "updated" => "soon"}) == ~s(text ~ "rate limit")
    end
  end

  describe "the field filters a request names" do
    test "an ancestor is a page id, kept as the number it is" do
      assert cql(%{"q" => "roadmap", "ancestor" => "1234"}) ==
               ~s(text ~ "roadmap" AND ancestor = 1234)
    end

    test "an ancestor that is not a number adds no filter" do
      assert cql(%{"q" => "roadmap", "ancestor" => "MFS"}) == ~s(text ~ "roadmap")
    end

    # The screens send lists and the API sends strings; both name the same
    # spaces, so both have to read the same way.
    test "several spaces are any of them, whether written as a list or as commas" do
      from_list = cql(%{"q" => "roadmap", "spaces" => ["DS", "MFS"]})

      assert from_list == cql(%{"q" => "roadmap", "spaces" => " DS, MFS "})
      assert from_list == ~s{text ~ "roadmap" AND (space = "DS" OR space = "MFS")}
    end

    test "a filter left empty is not a filter" do
      assert cql(%{"q" => "roadmap", "space" => nil, "creator" => "  "}) ==
               ~s(text ~ "roadmap")
    end

    test "a window of dates is a lower and an upper bound" do
      assert cql(%{"q" => "roadmap", "from" => "2026-01-01", "to" => "2026-06-30"}) ==
               ~s{text ~ "roadmap" AND lastmodified > "2026-01-01" AND lastmodified < "2026-06-30"}
    end

    test "a bound that is not a date binds nothing" do
      assert cql(%{"q" => "roadmap", "from" => "soon", "to" => "whenever"}) ==
               ~s(text ~ "roadmap")
    end

    test "one type is a type, several are any of them" do
      assert cql(%{"q" => "roadmap", "type" => "page"}) == ~s{text ~ "roadmap" AND type = page}

      assert cql(%{"q" => "roadmap", "types" => "page,blogpost"}) ==
               ~s{text ~ "roadmap" AND (type = page OR type = blogpost)}
    end

    test "a type the mirror does not hold adds no filter" do
      assert cql(%{"q" => "roadmap", "type" => "folder"}) == ~s(text ~ "roadmap")
    end
  end

  defp cql(params) do
    assert {:ok, cql, _terms} = Filters.to_cql(params)
    cql
  end

  defp today, do: Date.utc_today() |> Date.to_iso8601()
  defp days_ago(days), do: Date.utc_today() |> Date.add(-days) |> Date.to_iso8601()
end
