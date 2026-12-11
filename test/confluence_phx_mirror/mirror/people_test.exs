defmodule ConfluencePhxMirror.Mirror.PeopleTest do
  @moduledoc """
  The site's side of the story: which people the content names, and which
  groups the sync read for each of them.
  """
  use ConfluencePhxMirror.DataCase, async: false

  @moduletag :empty_mirror

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror

  test "membership can be recorded one person at a time" do
    {:ok, 2} =
      Mirror.replace_subject_groups(
        %{account_id: "557058:jane.doe", display_name: "Jane Doe"},
        ["confluence-users", "product-team"]
      )

    assert Mirror.member_of_group?(["557058:jane.doe"], "Product-Team")
  end

  test "learning an account's groups again replaces what it had" do
    identity = %{email: "Jane@Example.com", display_name: "Jane"}

    {:ok, _} = Mirror.replace_subject_groups(identity, ["confluence-users"])
    {:ok, _} = Mirror.replace_subject_groups(identity, ["confluence-admins"])

    refute Mirror.member_of_group?(["jane@example.com"], "confluence-users")
    assert Mirror.member_of_group?(["jane@example.com"], "confluence-admins")
  end

  test "the people the content names are listed once each, with their groups" do
    space = space_fixture()

    page_fixture(space, %{author_name: "Jane Doe", author_account_id: "557058:jane"})
    page_fixture(space, %{author_name: "Jane Doe", author_account_id: "557058:jane"})

    {:ok, _} = Mirror.replace_subject_groups(%{account_id: "557058:jane"}, ["confluence-users"])

    assert [%{display_name: "Jane Doe", groups: ["confluence-users"]}] = Mirror.people()
  end

  test "an account that only ever commented is a person too" do
    space = space_fixture()
    page = page_fixture(space)

    comment_fixture(page, %{author_name: "Sam Rivera", author_account_id: "557058:sam"})

    assert Enum.map(Mirror.known_identities(), & &1.display_name) == ["Sam Rivera"]
  end

  describe "a page of people and how many there are" do
    test "is the page the list shows, with the total the pager needs" do
      space = space_fixture()

      for {name, id} <- [{"Ada Okafor", "557058:ada"}, {"Luis Ferreira", "557058:luis"}] do
        page_fixture(space, %{author_name: name, author_account_id: id})
      end

      assert %{items: [%{display_name: "Ada Okafor"}], total: 2} =
               Mirror.people_page(limit: 1, offset: 0)
    end

    test "counts a person once however many pages name them" do
      space = space_fixture()

      for _ <- 1..3 do
        page_fixture(space, %{author_name: "Jane Doe", author_account_id: "557058:jane"})
      end

      assert %{items: [%{display_name: "Jane Doe"}], total: 1} = Mirror.people_page()
    end

    test "a page past the end still knows how many there are" do
      space = space_fixture()
      page_fixture(space, %{author_name: "Jane Doe", author_account_id: "557058:jane"})

      assert %{items: [], total: 1} = Mirror.people_page(limit: 10, offset: 40)
    end

    test "agrees with the list and the count asked separately" do
      space = space_fixture()

      for {name, id} <- [{"Ada Okafor", "557058:ada"}, {"Luis Ferreira", "557058:luis"}] do
        page_fixture(space, %{author_name: name, author_account_id: id})
      end

      assert %{items: items, total: total} = Mirror.people_page(limit: 10)
      assert items == Mirror.people(limit: 10)
      assert total == Mirror.count_people()
    end

    test "the filter narrows the page and the total together" do
      space = space_fixture()

      for {name, id} <- [{"Ada Okafor", "557058:ada"}, {"Luis Ferreira", "557058:luis"}] do
        page_fixture(space, %{author_name: name, author_account_id: id})
      end

      assert %{items: [%{display_name: "Ada Okafor"}], total: 1} =
               Mirror.people_page(query: "ada")
    end
  end
end
