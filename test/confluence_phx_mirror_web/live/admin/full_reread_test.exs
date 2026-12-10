defmodule ConfluencePhxMirrorWeb.Admin.FullRereadTest do
  @moduledoc """
  "Re-sync everything" is the heaviest thing an administrator can ask for: every
  page and attachment fetched and rendered again, changed or not. It is the second
  half of one press — "Sync now" and its caret, joined — never a button of equal
  weight beside it, and it asks before it queues.

  What it queues is a sweep — one sync per space — rather than a single
  site-sized run, because that run is what a 1 GB node cannot hold in memory.
  """
  use ConfluencePhxMirrorWeb.ConnCase, async: false
  use Oban.Testing, repo: ConfluencePhxMirror.Repo

  import ConfluencePhxMirror.Fixtures
  import Phoenix.LiveViewTest

  alias ConfluencePhxMirror.Sync.SweepWorker

  setup %{conn: conn} do
    ops = user_fixture(%{email: "ops@example.com", role: "admin"})

    {:ok, conn: Plug.Test.init_test_session(conn, %{"user_id" => ops.id})}
  end

  test "it is the caret beside Sync now, and the sentence says what it spends",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    document = view |> render() |> LazyHTML.from_fragment()

    # One press, two readings: the join holds both halves, and the heavy one is
    # behind the caret rather than beside the everyday press.
    assert LazyHTML.query(document, "#sync-now") |> LazyHTML.to_tree() |> length() == 1
    assert LazyHTML.query(document, "#sync-now-more") |> LazyHTML.to_tree() |> length() == 1
    assert LazyHTML.text(LazyHTML.query(document, ".join")) =~ "Sync now"

    # Inside the panel, not merely somewhere on the page: a press outside the
    # popup is a press nobody sees when the popup opens.
    assert LazyHTML.query(document, "#sync-now-more .dropdown-content #sync-now-force")
           |> LazyHTML.to_tree()
           |> length() == 1

    # The panel names what it costs in one line, and the confirm is the only
    # question asked: a paragraph that repeats the note is read by nobody.
    panel = LazyHTML.text(LazyHTML.query(document, "#sync-now-more .dropdown-content"))
    assert panel =~ "Re-sync everything"
    assert panel =~ "Every page and attachment is fetched again"
    assert panel =~ "New content only"
    assert panel =~ "no group membership"

    # The native confirm is what stops the finger: it has to name what it does,
    # not ask "are you sure?" — and it is the tool's own box, not the browser's.
    # What it asks is a question, so pressing the press queues nothing by itself.
    view |> element("#sync-now-force") |> render_click()

    assert has_element?(view, "#confirm")
    assert view |> element("#confirm-title") |> render() =~ "Re-sync every page and attachment"
    assert all_enqueued(worker: SweepWorker) == []
  end

  test "once confirmed, it queues a sweep that re-reads rather than a diff", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    view |> element("#sync-now-force") |> render_click()
    view |> element("#confirm-accept") |> render_click()

    assert has_element?(view, "#dashboard-job-queued")
    assert has_element?(view, ~s(#dashboard-job-queued-link[href^="/admin/jobs#job-"]))

    assert [job] = all_enqueued(worker: SweepWorker)
    assert job.args["trigger"] =~ "re-reading everything"
    # A diff is the schedule's job; a re-read must not be queued as one.
    assert all_enqueued(worker: ConfluencePhxMirror.Sync.SnapshotWorker) == []
  end

  # The third reading of the press: what changed, and nothing about the people
  # who wrote it. On a site whose biggest group is the whole staff, the ordinary
  # press spends its run on group membership; this one does not ask.
  test "New content only queues a diff that leaves the people alone", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    view |> element("#sync-now-content") |> render_click()

    assert has_element?(view, "#dashboard-job-queued")

    assert [job] = all_enqueued(worker: ConfluencePhxMirror.Sync.SnapshotWorker)
    assert job.args["identities"] == "skip"
    assert job.args["scope"] =~ "without users and groups"
    assert all_enqueued(worker: SweepWorker) == []
  end
end
