defmodule ConfluencePhxMirror.Sync.CurrentRunTest do
  @moduledoc """
  The run the overview draws as being in flight.

  The live strip reads that row every tick, so the rule about which row it is —
  the newest one still marked `running`, whatever else the table holds — lives
  with the runs rather than in a query inside a screen.
  """

  use ConfluencePhxMirror.DataCase, async: false

  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SyncRun

  test "the newest run still marked running is the one in flight" do
    older = running(5)
    newer = running(1)

    assert Sync.current_run().id == newer.id
    refute Sync.current_run().id == older.id
  end

  test "a run that has finished is not in flight" do
    finished(1)

    assert Sync.current_run() == nil
  end

  defp running(minutes_ago) do
    insert("running", minutes_ago, nil)
  end

  defp finished(minutes_ago) do
    insert("succeeded", minutes_ago, DateTime.utc_now() |> DateTime.truncate(:second))
  end

  defp insert(status, minutes_ago, finished_at) do
    started_at =
      DateTime.utc_now() |> DateTime.add(-minutes_ago * 60, :second) |> DateTime.truncate(:second)

    {:ok, run} =
      %SyncRun{}
      |> SyncRun.changeset(%{
        source: "confluence-demo",
        mode: "snapshot",
        status: status,
        started_at: started_at,
        finished_at: finished_at
      })
      |> Repo.insert()

    run
  end
end
