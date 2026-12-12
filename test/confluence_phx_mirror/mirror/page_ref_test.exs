defmodule ConfluencePhxMirror.Mirror.PageRefTest do
  @moduledoc """
  A titled link is resolved to an address, not to a page: the three fields a URL
  is built from, read as one row.

  What a titled link must not do is read the page — a body can carry a dozen of
  them and each one would drag two bodies and a preloaded space along for a URL.
  """

  use ConfluencePhxMirror.DataCase, async: true

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.Page

  test "answers with the address of the page it names" do
    page =
      page_fixture(space_fixture(%{key: "REF"}), %{
        title: "Getting Started",
        slug: "Getting+Started",
        body_storage: "<p>never read for this question</p>",
        body_export: "<p>never read for this question</p>"
      })

    assert %{space_key: "REF", confluence_id: confluence_id, slug: "Getting+Started"} =
             Mirror.page_ref_by_title("ref", "Getting Started")

    assert confluence_id == page.confluence_id
  end

  test "answers with nothing for a title no live page carries" do
    space = space_fixture(%{key: "REF"})
    trashed = page_fixture(space, %{title: "In The Bin"})

    Repo.update_all(from(p in Page, where: p.id == ^trashed.id),
      set: [deleted_at: DateTime.utc_now()]
    )

    assert Mirror.page_ref_by_title("REF", "In The Bin") == nil
    assert Mirror.page_ref_by_title("REF", "No Such Page") == nil
  end

  # A repair pass over an already-rendered body holds no index, so it asks for
  # one page at a time — by the id a link carries, which a body writes as text
  # as often as it writes it as a number.
  test "one page's identity is answered by its id, however the link wrote it" do
    page = page_fixture(space_fixture(%{key: "ONE"}), %{title: "Here", slug: "Here"})

    assert %{space_key: "ONE", slug: "Here", confluence_id: confluence_id} =
             Mirror.page_ref(page.confluence_id)

    assert confluence_id == page.confluence_id
    assert Mirror.page_ref(to_string(page.confluence_id)) == Mirror.page_ref(page.confluence_id)
  end

  test "a link to a page the mirror does not hold has no identity" do
    space = space_fixture(%{key: "ONE"})
    trashed = page_fixture(space, %{title: "It Was Here"})

    Repo.update_all(from(p in Page, where: p.id == ^trashed.id),
      set: [deleted_at: DateTime.utc_now()]
    )

    assert Mirror.page_ref(trashed.confluence_id) == nil
    assert Mirror.page_ref("not an id") == nil
    assert Mirror.page_ref(999_999_999) == nil
  end

  # `/download/attachments/embedded-page/KEY/Title/file` names the page that owns
  # the file by its title, not its id — the shape a page include leaves behind.
  test "a file named by its page's title is resolved to the file's address" do
    page = page_fixture(space_fixture(%{key: "EMB"}), %{title: "Included Page"})
    file = attachment_fixture(page, %{filename: "chart.png"})

    ref = Mirror.attachment_ref_on_page("EMB", "Included Page", "chart.png")

    assert ref.filename == "chart.png"
    assert ref.confluence_id == file.confluence_id
    assert ref.page_confluence_id == page.confluence_id
    assert ref.space_key == "EMB"

    assert Mirror.attachment_ref_on_page("EMB", "No Such Page", "chart.png") == nil
    assert Mirror.attachment_ref_on_page("EMB", "Included Page", "absent.png") == nil
  end
end
