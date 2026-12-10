defmodule ConfluencePhxMirror.Sync.SnapshotWorkerTest do
  @moduledoc """
  The scheduled pull: what the arguments mean, and what the worker does with the
  outcome.

  A source that lists nothing keeps these tests about the worker — an empty
  listing is still a successful run, and the demo snapshot is exercised by
  `SyncTest`.
  """

  use ConfluencePhxMirror.DataCase, async: false

  alias ConfluencePhxMirror.Audit.Event
  alias ConfluencePhxMirror.Confluence.{EmptyListingSource, FailingSource}
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync.{Gate, SnapshotWorker, SyncRun}
  alias ConfluencePhxMirror.TestConfig

  setup do
    configure_source(EmptyListingSource)
    :ok
  end

  test "the schedule pulls only what changed" do
    assert :ok = perform_job(SnapshotWorker, %{})

    assert last_run().mode == "incremental"
    assert last_run().status == "succeeded"
  end

  test "mode: snapshot asks for a full re-read" do
    assert :ok = perform_job(SnapshotWorker, %{"mode" => "snapshot"})

    assert last_run().mode == "snapshot"
  end

  test "identities: skip is a pull that reads the content and nobody's membership" do
    assert :ok = perform_job(SnapshotWorker, %{"identities" => "skip"})

    assert last_run().scope =~ "without users and groups"
    assert last_run().stats["group_members"] == 0
    assert last_run().stats["accounts"] == nil
  end

  test "an unknown mode is an incremental pull, not a full one" do
    assert :ok = perform_job(SnapshotWorker, %{"mode" => "everything"})

    assert last_run().mode == "incremental"
  end

  test "the trigger names the asker in the audit trail" do
    assert :ok = perform_job(SnapshotWorker, %{"trigger" => "an administrator"})

    assert finished_entry(last_run()).metadata["trigger"] == "an administrator"
  end

  test "without a trigger the audit says it was the schedule" do
    assert :ok = perform_job(SnapshotWorker, %{})

    assert finished_entry(last_run()).metadata["trigger"] == "the sync schedule"
  end

  test "a source that cannot be reached fails the run, and hands the reason to Oban" do
    configure_source(FailingSource)

    assert {:error, message} = perform_job(SnapshotWorker, %{})
    assert message =~ ":unreachable"

    assert last_run().status == "failed"
    assert last_run().error =~ "unreachable"
  end

  # A press that lands while a sweep or another pull holds the gate used to come
  # back `:ok`: the job read "completed", the operator was told nothing, and not
  # one request had been made — a sync that never happened, reported as one.
  test "a run that finds another one in flight waits for it instead of finishing" do
    runs_before = Repo.aggregate(SyncRun, :count)

    result =
      Gate.exclusive(fn _owner ->
        perform_job(SnapshotWorker, %{"trigger" => "the admin dashboard, by ops@example.com"})
      end)

    assert {:ok, {:snooze, 60}} = result
    assert Repo.aggregate(SyncRun, :count) == runs_before
  end

  test "the schedule's own tick waits for the run in flight too" do
    runs_before = Repo.aggregate(SyncRun, :count)

    result = Gate.exclusive(fn _owner -> perform_job(SnapshotWorker, %{}) end)

    assert {:ok, {:snooze, 60}} = result
    assert Repo.aggregate(SyncRun, :count) == runs_before
  end

  defp configure_source(source), do: TestConfig.put(:source, source)

  defp last_run do
    Repo.one(from run in SyncRun, order_by: [desc: run.id], limit: 1)
  end

  defp finished_entry(run) do
    Repo.one(
      from event in Event,
        where: event.action == "sync.finished" and event.entity_id == ^to_string(run.id),
        order_by: [desc: event.id],
        limit: 1
    )
  end
end
