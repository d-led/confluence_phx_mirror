defmodule ConfluencePhxMirrorWeb.Admin.SyncNowTest do
  @moduledoc """
  "Sync now" queues what changed across the site, which is the right press for a
  mirror. The tool is not a mirror of a site, though: it is a mirror of the
  spaces someone chose, so a run over "everything" is cancelled the moment it
  starts. The press says so instead of leaving a `cancelled` row behind, because
  a row in the job list cannot tell the person which screen to open next.
  """

  use ConfluencePhxMirrorWeb.ConnCase, async: false
  use Oban.Testing, repo: ConfluencePhxMirror.Repo

  import ConfluencePhxMirror.Fixtures
  import Phoenix.LiveViewTest

  alias ConfluencePhxMirror.Sync.SnapshotWorker
  alias ConfluencePhxMirror.TestConfig

  setup %{conn: conn} do
    ops = user_fixture(%{email: "ops@example.com", role: "admin"})

    {:ok, conn: Plug.Test.init_test_session(conn, %{"user_id" => ops.id})}
  end

  test "a mirror queues the run", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    view |> element("#sync-now") |> render_click()

    assert_enqueued(worker: SnapshotWorker)
  end

  test "a tool with no spaces chosen says which screen to open, and queues nothing",
       %{conn: conn} do
    TestConfig.put(:desktop_tool, true)
    {:ok, view, _html} = live(conn, ~p"/admin")

    html = view |> element("#sync-now") |> render_click()

    assert html =~ "no spaces chosen yet"
    assert html =~ "Choose the spaces to mirror on the Desktop screen first"
    refute_enqueued(worker: SnapshotWorker)
  end
end
