defmodule ConfluencePhxMirrorWeb.SpaceResyncTest do
  @moduledoc """
  An administrator can ask the mirror to re-read one whole space — its pages and
  everything that hangs off them — from the space's own screen. A reader can
  neither see the control nor take the address behind it, and an administrator
  who is not offered it on some other space's page is not offered a surprise.

  The read happens in the background, so what a request can be held to is the job
  it queues and the screen it goes back to.
  """
  use ConfluencePhxMirrorWeb.ConnCase, async: false
  use Oban.Testing, repo: ConfluencePhxMirror.Repo

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Demo
  alias ConfluencePhxMirror.Mirror.URLs
  alias ConfluencePhxMirror.Sync.SpaceWorker

  setup %{conn: conn} do
    demo_snapshot!()
    {:ok, conn: log_in_admin(conn)}
  end

  test "an administrator's space offers a resync, and taking it queues a read of that space",
       %{conn: conn} do
    served = html_response(get(conn, space_path()), 200)
    document = LazyHTML.from_fragment(served)

    assert LazyHTML.query(document, resync_control()) |> Enum.count() == 1

    taken = conn |> post(resync_path()) |> redirected_to()

    assert taken == space_path()

    # A read on request is not the same job as a read: "re-read this space" is
    # what the press says, so every page is read again even when its version
    # stands still (`Sync` is what acts on it).
    assert_enqueued(
      worker: SpaceWorker,
      args: %{"space_key" => "ENG", "force" => true}
    )
  end

  # The everyday press is the one on the button: land the listing again and copy
  # what the site moved. The forced re-read is behind the caret, because it costs
  # what the first sync cost.
  test "the plain press reads what changed, and is not forced", %{conn: conn} do
    document = LazyHTML.from_fragment(html_response(get(conn, space_path()), 200))

    assert LazyHTML.query(document, sync_control()) |> Enum.count() == 1

    # One form, two addresses: the plain press is the form's action and the forced
    # one is its own submit button, which is what keeps the pair one `join`.
    assert LazyHTML.query(document, "#{sync_control()} #{resync_control()}") |> Enum.any?()

    assert conn |> post(URLs.space_sync_path("ENG")) |> redirected_to() == space_path()

    assert_enqueued(worker: SpaceWorker, args: %{"space_key" => "ENG", "force" => false})
  end

  # The expensive press belongs to the panel, not merely to the page: a control
  # outside the popup is a control nobody sees when the popup opens.
  test "the forced press is drawn inside the caret's panel", %{conn: conn} do
    document = LazyHTML.from_fragment(html_response(get(conn, space_path()), 200))

    inside = "#sync-space-more-panel #{resync_control()}"
    assert LazyHTML.query(document, inside) |> Enum.count() == 1
  end

  # The second reading of the space's press: the space's pages and files, with
  # nobody's membership read. A site whose biggest group is the whole staff is
  # where this saves the run.
  test "the caret offers the space without anyone's membership", %{conn: conn} do
    document = LazyHTML.from_fragment(html_response(get(conn, space_path()), 200))

    assert LazyHTML.query(document, "#sync-space-more-panel #sync-space-content")
           |> Enum.count() == 1

    conn
    |> post(URLs.space_sync_path("ENG") <> "?identities=skip")
    |> redirected_to()

    assert_enqueued(
      worker: SpaceWorker,
      args: %{"space_key" => "ENG", "identities" => "skip"}
    )
  end

  # The space's press belongs to the page's own row of facts and presses, so the
  # two sit beside each other however the row wraps; drawn as a sibling of the
  # row it fell onto a line of its own.
  test "the space-wide press is drawn in the row that carries the page's own press",
       %{conn: conn} do
    document = LazyHTML.from_fragment(html_response(get(conn, space_path()), 200))

    assert in_the_page_row?(document, resync_control())
    assert in_the_page_row?(document, "#resync-page")
    assert in_the_page_row?(document, "#sync-page")
  end

  test "a page of the space that is not its home offers no space-wide press", %{conn: conn} do
    served = html_response(get(conn, other_page_path()), 200)
    document = LazyHTML.from_fragment(served)

    assert Enum.empty?(LazyHTML.query(document, resync_control()))
  end

  test "a reader is offered no resync and cannot take one", %{conn: _admin} do
    # Both doors draw the press — the space's home page and the overview's own
    # header — and a reader is offered it on neither.
    for path <- [space_path(), overview_path()] do
      document = build_conn() |> get(path) |> html_response(200) |> LazyHTML.from_fragment()
      assert Enum.empty?(LazyHTML.query(document, resync_control()))
    end

    refused = build_conn() |> post(resync_path())
    assert html_response(refused, 404)
    refute_enqueued(worker: SpaceWorker)
  end

  defp space_path, do: URLs.space_path("ENG")

  defp overview_path, do: URLs.space_overview_path("ENG")

  defp other_page_path,
    do: URLs.page_path("ENG", Demo.open_page(), Demo.open_page_slug())

  defp resync_path, do: URLs.space_resync_path("ENG")

  # The action is a plain form: it must work on a page served from the cache, so
  # it carries a CSRF token and no LiveView wiring. The forced press is a submit
  # button of that same form with its own `formaction`.
  defp resync_control, do: ~s(button[formaction="#{resync_path()}"])

  defp sync_control, do: ~s(form[action="#{URLs.space_sync_path("ENG")}"][method="post"])

  # The page the space lands on is the space's home page, and its own presses name
  # the page rather than the space: they are drawn in its row of facts, one by id
  # and the forced one by its action.
  defp in_the_page_row?(document, control),
    do: LazyHTML.query(document, "#page-meta #{control}") |> Enum.count() == 1
end
