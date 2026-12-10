defmodule ConfluencePhxMirror.Sync.JobWhileASyncRunsTest do
  @moduledoc """
  A job that arrives while the mirror is already reading comes back later.

  The gate means one sync at a time, and Oban's word for "not now" is a snooze:
  an attempt spent on a busy mirror is an attempt a webhook cannot get back. How
  long it waits depends on what is in flight — a whole-site run is reading the
  very space the job names, so the job waits longer than for a run that is only
  reading one page.
  """

  use ConfluencePhxMirror.DataCase, async: false

  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{Gate, PageWorker, SpaceWorker, SyncRun}

  test "a job waits a minute while the whole site is being read" do
    running("snapshot")

    assert {:ok, {:snooze, 60}} =
             Gate.exclusive(fn _owner ->
               perform_job(PageWorker, %{"confluence_id" => 42})
             end)
  end

  test "a job waits half that while only one space is being read" do
    running("space")

    assert {:ok, {:snooze, 30}} =
             Gate.exclusive(fn _owner ->
               perform_job(SpaceWorker, %{"space_key" => "ENG"})
             end)
  end

  # The worker's own answer, asked without the gate: a page job that finds the
  # mirror free starts its run as usual, so the wait above is the busy case and
  # not what a page job always does.
  test "with nothing in flight the job runs, and no wait is involved" do
    assert :ok = perform_job(PageWorker, %{"confluence_id" => 1002})
  end

  defp running(mode) do
    {:ok, run} =
      %SyncRun{}
      |> SyncRun.changeset(%{
        source: "confluence-demo",
        mode: mode,
        status: "running",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()

    run
  end
end
