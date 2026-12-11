defmodule ConfluencePhxMirror.Mirror.LabelTest do
  @moduledoc """
  A page's label set is written as a whole — the join rows, the label rows they
  name, and the denormalised array the queries narrow by. The writer does it in
  three statements for the page rather than three per label, so these cases hold
  what a reader sees: the list it was given, one label two pages share, and a list
  that is now empty.
  """

  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.Page
  alias ConfluencePhxMirror.Repo

  test "a page's labels are the list it was given, and nothing else" do
    page = page_fixture(space_fixture(%{key: "LBL"}))

    {:ok, _} = Mirror.replace_labels(page, ["Architecture", "runbook"])
    assert labels_of(page) == ["architecture", "runbook"]

    # What a re-read says now, not what it said before: the set is replaced.
    {:ok, _} = Mirror.replace_labels(page, ["runbook"])
    assert labels_of(page) == ["runbook"]

    {:ok, _} = Mirror.replace_labels(page, [])
    assert labels_of(page) == []
  end

  # The label row is the site's, not the page's: a second page carrying the same
  # name joins the one that is there instead of adding a twin.
  test "a label two pages share is one label, counted twice" do
    space = space_fixture(%{key: "SHR"})
    first = page_fixture(space, %{confluence_id: 88_001})
    second = page_fixture(space, %{confluence_id: 88_002})

    {:ok, _} = Mirror.replace_labels(first, ["runbook"])
    {:ok, _} = Mirror.replace_labels(second, ["runbook"])

    assert Mirror.labels_in_space(space.id) == [{"runbook", 2}]
  end

  # The name is written the way the mirror spells labels, whatever the site or a
  # person typed: the CQL filter and the label pages all match on this spelling.
  test "a label is stored in the mirror's spelling" do
    space = space_fixture(%{key: "SPL"})
    page = page_fixture(space, %{confluence_id: 88_003})

    {:ok, _} = Mirror.replace_labels(page, ["Runbook", "runbook ", ""])

    assert labels_of(page) == ["runbook"]
    assert Mirror.labels_in_space(space.id) == [{"runbook", 1}]
  end

  defp labels_of(page), do: Repo.get!(Page, page.id).labels
end
