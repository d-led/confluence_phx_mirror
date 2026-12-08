defmodule ConfluencePhxMirror.Desktop.QuitMidJobTest do
  @moduledoc """
  Closing the window while a mirror is going.

  The window stops the sidecar by closing a pipe, so the release shuts down on
  purpose — but "on purpose" is still a stop in the middle of a page, and what is
  left behind is a run row saying `running`, a job saying `executing` and a lease
  saying "held". The next launch used to read that as work in progress and wait
  for the lease to lapse, then for a sixty-second grace on top, before settling a
  run nobody was doing.

  What has to be true when the tool starts again: the lease is gone, the run says
  it was stopped and why, the job is not left executing, and pressing Mirror
  starts a new run rather than refusing as busy.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias ConfluencePhxMirror.Desktop
  alias ConfluencePhxMirror.Desktop.Jobs
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync.{Gate, SpaceWorker, SyncRun}
  alias Oban.Job

  setup do
    home = Path.join(System.tmp_dir!(), "cm-quit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous =
      for key <- [:workspace_home, :desktop_credentials, :source],
          do: {key, Application.get_env(:confluence_phx_mirror, key)}

    File.write!(Path.join(home, "settings.json"), JSON.encode_to_iodata!(%{"site" => nil}))

    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Desktop.Credentials.Memory)
    Application.put_env(:confluence_phx_mirror, :source, ConfluencePhxMirror.Confluence.DemoSource)

    on_exit(fn ->
      Application.stop(:confluence_phx_mirror)
      for {key, value} <- previous, do: restore(key, value)
      File.rm_rf!(home)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  # The state a hard stop leaves: a run that says it is going, a job that says it
  # is executing, and a lease that reads as held because its owner simply vanished.
  defp leave_a_run_behind do
    {:ok, run} =
      %SyncRun{}
      |> SyncRun.changeset(%{
        source: "demo",
        mode: "space",
        status: "running",
        scope: "space ds",
        job_id: 1,
        started_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()

    {:ok, job} =
      %{space_key: "ds", trigger: "the desktop tool"}
      |> SpaceWorker.new(schedule_in: 3600)
      |> Oban.insert()

    # What Oban leaves when a job's process disappears: the row says executing,
    # and the attempt it counted is stamped.
    Repo.update_all(from(j in Job, where: j.id == ^job.id),
      set: [state: "executing", attempted_at: DateTime.add(DateTime.utc_now(), -30, :second)]
    )
    claim_lease()

    run
  end

  defp claim_lease do
    Repo.query!(
      "INSERT INTO sync_gate (id, owner, expires_at) VALUES (true, $1, $2) " <>
        "ON CONFLICT (id) DO UPDATE SET owner = $1, expires_at = $2",
      ["a process that is gone", DateTime.add(DateTime.utc_now(), 30, :second)]
    )

    assert Gate.held?()
  end

  test "a restart settles a run the window was closed in the middle of" do
    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)
    run = leave_a_run_behind()

    # The launch that follows the quit, in the same catalogue.
    Application.stop(:confluence_phx_mirror)
    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)

    refute Gate.held?()

    settled = Repo.get!(SyncRun, run.id)
    assert settled.status == "failed"
    assert settled.error =~ "stopped before it finished"

    refute Enum.any?(waiting_jobs(), &(&1.state == "executing"))

    # And the screen's own question has a different answer than "busy".
    assert %{state: state} = Jobs.status()
    refute state == :running
  end

  test "the lease of a process that is gone can be dropped without waiting" do
    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)
    claim_lease()

    assert Gate.release_abandoned() == 1
    refute Gate.held?()
  end

  defp waiting_jobs do
    Repo.all(from j in Job, where: j.queue == "sync")
  end
end
