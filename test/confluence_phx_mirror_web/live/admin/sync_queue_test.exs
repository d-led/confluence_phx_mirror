defmodule ConfluencePhxMirrorWeb.Admin.SyncQueueTest do
  @moduledoc """
  The syncs still waiting are lines in the same list as the runs that already
  happened, and each one can be dropped before anything picks it up.
  """
  # Sequential: it drives a real sync run, and a mirror has one gate row — two
  # runs beside each other would take it from one another.
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import Ecto.Query
  import ConfluencePhxMirror.Fixtures
  import Phoenix.LiveViewTest

  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SpaceWorker

  setup %{conn: conn} do
    ops = user_fixture(%{email: "ops@example.com", role: "admin"})

    {:ok, conn: Plug.Test.init_test_session(conn, %{"user_id" => ops.id})}
  end

  test "the eight runs on screen can be left for the whole history", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    # The table is a window; the database keeps every run, so the section header
    # carries the way out of it.
    assert has_element?(view, "#sync-runs-export-csv[href='/admin/sync-runs/export?format=csv']")

    assert has_element?(
             view,
             "#sync-runs-export-jsonl[href='/admin/sync-runs/export?format=jsonl']"
           )
  end

  test "a waiting sync sits in the run list with a button that drops it", %{conn: conn} do
    job = queued_space_sync("MFS")

    {:ok, view, _html} = live(conn, ~p"/admin")

    assert has_element?(view, "#sync-runs #cancel-queued-#{job.id}")
    assert render(view) =~ "space MFS"
  end

  test "a finished run says what it listed, what it fetched and what it skipped", %{conn: conn} do
    {:ok, run} =
      %ConfluencePhxMirror.Sync.SyncRun{}
      |> ConfluencePhxMirror.Sync.SyncRun.changeset(%{
        source: "confluence-demo",
        mode: "incremental",
        status: "succeeded",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second),
        finished_at: DateTime.utc_now() |> DateTime.truncate(:second),
        stats: %{"pages" => 10, "changed" => 3, "unchanged" => 7}
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/admin")

    # A run's numbers are its own window, not the mirror's size — and "listed"
    # is the two others added up, which is what a reader checks them by.
    row = view |> element("#sync-run-#{run.id}") |> render()
    assert row =~ ">10<"
    assert row =~ ">3<"
    assert row =~ ">7<"
  end

  test "a run that only caught up on page details does not read as a row of zeros", %{conn: conn} do
    {:ok, run} =
      %ConfluencePhxMirror.Sync.SyncRun{}
      |> ConfluencePhxMirror.Sync.SyncRun.changeset(%{
        source: "confluence-demo",
        mode: "incremental",
        status: "succeeded",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second),
        finished_at: DateTime.utc_now() |> DateTime.truncate(:second),
        stats: %{"pages" => 0, "changed" => 0, "unchanged" => 0, "details_caught_up" => 150}
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/admin")

    # Listing nothing is true of such a run; the details column is what it did.
    row = view |> element("#sync-run-#{run.id}") |> render()
    assert row =~ ">0<"
    assert row =~ ">150<"
  end

  test "a finished run still says who asked for it", %{conn: conn} do
    {:ok, run} = Sync.run(:snapshot, trigger: "the admin dashboard, by ops@example.com")

    {:ok, view, _html} = live(conn, ~p"/admin")

    assert view |> element("#sync-run-#{run.id}") |> render() =~
             "the admin dashboard, by ops@example.com"
  end

  test "dropping a waiting sync cancels the job and takes its line away", %{conn: conn} do
    job = queued_space_sync("MFS")
    {:ok, view, _html} = live(conn, ~p"/admin")

    view |> element("#cancel-queued-#{job.id}") |> render_click()

    refute has_element?(view, "#cancel-queued-#{job.id}")
    assert state_of(job) == "cancelled"
    assert render(view) =~ "that sync will not run"
  end

  test "a sync that already started is a run, not a queue line", %{conn: conn} do
    job = queued_space_sync("MFS")
    set_state(job, "executing")

    {:ok, view, _html} = live(conn, ~p"/admin")

    refute has_element?(view, "#cancel-queued-#{job.id}")
    assert state_of(job) == "executing"
  end

  test "a run in flight says what it is doing and how far it has got", %{conn: conn} do
    # The dashboard abandons a "running" run whose node is gone, so this one has
    # to look alive: the lease is the mirror's own way of saying so.
    hold_gate()
    run = start_running_run(%{"pages" => 120, "changed" => 120, "phase" => "details"})

    {:ok, view, _html} = live(conn, ~p"/admin")

    assert has_element?(view, "#sync-progress")
    assert view |> element("#sync-phase") |> render() =~ "comments, files and restrictions"
    assert render(view) =~ "120"

    # The run's number is what the log and the API name it by, and the button
    # that stops it sits in its own row, beside the Drop of a queued job.
    assert view |> element("#sync-run-#{run.id}") |> render() =~ ">#{run.id}<"
    assert has_element?(view, "#sync-run-#{run.id} #cancel-sync-#{run.id}")
  end

  test "the strip moves when the run moves, not on the next timer", %{conn: conn} do
    hold_gate()
    run = start_running_run(%{"pages" => 3, "phase" => "people"})

    {:ok, view, _html} = live(conn, ~p"/admin")
    assert view |> element("#sync-phase") |> render() =~ "identities and their groups"

    # What the sync does to its own row, and what a reader sees as a result.
    Repo.update_all(from(r in ConfluencePhxMirror.Sync.SyncRun, where: r.id == ^run.id),
      set: [stats: %{"pages" => 9, "phase" => "details"}]
    )

    Sync.announce(run.id)

    assert view |> element("#sync-phase") |> render() =~ "page bodies"
    assert render(view) =~ "9"
  end

  test "a run's own row moves with it, not on the next timer", %{conn: conn} do
    hold_gate()
    run = start_running_run(%{"pages" => 3, "changed" => 3, "phase" => "details"})

    {:ok, view, _html} = live(conn, ~p"/admin")

    # A run that is still going is measured to now, not to an end it has not
    # got: the question the column answers is "how long has this been going".
    duration = view |> element("#sync-run-#{run.id} td:nth-of-type(6)") |> render()
    refute duration =~ "—"

    # The details phase announces what it has read, ten pages at a time. The row
    # is the state, so the table says it without waiting for the slow tick.
    Repo.update_all(from(r in ConfluencePhxMirror.Sync.SyncRun, where: r.id == ^run.id),
      set: [
        stats: %{"pages" => 3, "changed" => 3, "phase" => "details", "details_relisted" => 41}
      ]
    )

    Sync.announce(run.id)

    assert view |> element("#sync-run-#{run.id} td:nth-of-type(10)") |> render() =~ "41"
  end

  test "an identities run in flight counts members, not pages", %{conn: conn} do
    hold_gate()
    run = start_running_run(%{"group_members" => 41, "phase" => "people"}, mode: "people")

    {:ok, view, _html} = live(conn, ~p/\/admin/)

    strip = view |> element("#sync-progress") |> render()
    assert strip =~ "identities sync"
    assert strip =~ "reading identities and their groups"
    assert strip =~ "Members"
    assert strip =~ "41"
    refute strip =~ "Pages"

    # It listed no page, so its row says so with a dash, and the number it did
    # move sits under its name.
    row = view |> element("#sync-run-#{run.id}") |> render()
    assert row =~ "identities"
    assert row =~ "41 members read"
    assert row =~ "—"
  end

  test "cancelling a running sync records the request", %{conn: conn} do
    hold_gate()
    run = start_running_run(%{"pages" => 10, "changed" => 10, "phase" => "details"})

    {:ok, view, _html} = live(conn, ~p"/admin")

    view |> element("#cancel-sync-#{run.id}") |> render_click()

    # Stopping a run is asked in the page, so the row's press asks and the box
    # answers; nothing is stopped until the second press.
    assert has_element?(view, "#confirm")
    refute Repo.get!(ConfluencePhxMirror.Sync.SyncRun, run.id).cancel_requested_at

    view |> element("#confirm-accept") |> render_click()

    assert Repo.get!(ConfluencePhxMirror.Sync.SyncRun, run.id).cancel_requested_at
    assert render(view) =~ "the run is being stopped now"
  end

  defp hold_gate do
    Repo.update_all(from(g in "sync_gate"),
      set: [
        owner: "a test holding the gate",
        expires_at: DateTime.add(DateTime.utc_now(), 120, :second)
      ]
    )
  end

  defp start_running_run(stats, opts \\ []) do
    {:ok, run} =
      %ConfluencePhxMirror.Sync.SyncRun{}
      |> ConfluencePhxMirror.Sync.SyncRun.changeset(%{
        source: "confluence-demo",
        mode: Keyword.get(opts, :mode, "snapshot"),
        status: "running",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second),
        stats: stats
      })
      |> Repo.insert()

    run
  end

  defp queued_space_sync(key) do
    {:ok, job} = SpaceWorker.new(%{"space_key" => key, "trigger" => "a test"}) |> Oban.insert()
    job
  end

  defp set_state(job, state) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])
  end

  defp state_of(job), do: Repo.get!(Oban.Job, job.id).state
end
