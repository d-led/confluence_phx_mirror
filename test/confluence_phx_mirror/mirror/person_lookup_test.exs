defmodule ConfluencePhxMirror.Mirror.PersonLookupTest do
  @moduledoc """
  `find_author/1` answers for one account — from that account's own byline, from a
  byline written with no account id, or from a group the sync read — and gives the
  directory's shape (name, account id, how many pages, when it last changed).

  The rows are asked for one author at a time rather than read out of the
  directory's grouped pass over every page, so these are the cases that have to
  keep working: the count is the author's, a person with no content still answers,
  and a stranger answers with nothing.
  """

  use ConfluencePhxMirror.DataCase, async: true

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror

  test "an author is found by their byline, with the pages they wrote" do
    space = space_fixture()

    page_fixture(space, %{title: "One", author_name: "Jane Doe", author_account_id: "acc-jane"})
    page_fixture(space, %{title: "Two", author_name: "Jane Doe", author_account_id: "acc-jane"})

    page_fixture(space, %{title: "Other", author_name: "Sam Rivera", author_account_id: "acc-sam"})

    found = Mirror.find_author("acc-jane")

    assert found.name == "Jane Doe"
    assert found.account_id == "acc-jane"
    assert found.pages == 2
  end

  test "a byline written without an account id is found by its name" do
    page_fixture(space_fixture(), %{author_name: "Legacy Author", author_account_id: nil})

    found = Mirror.find_author("Legacy Author")

    assert found.name == "Legacy Author"
    assert is_nil(found.account_id)
  end

  test "a member of a synced group has an identity even with no content" do
    group_member_fixture(%{account_id: "acc-new", display_name: "New Joiner"})

    found = Mirror.find_author("acc-new")

    assert found.name == "New Joiner"
    assert found.pages == 0
  end

  test "an account the mirror has never seen has no identity" do
    assert Mirror.find_author("acc-stranger") == nil
  end
end
