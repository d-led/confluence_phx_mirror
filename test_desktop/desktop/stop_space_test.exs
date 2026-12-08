defmodule ConfluencePhxMirror.Desktop.StopSpaceTest do
  @moduledoc """
  Stopping one space's mirror, with the queue a real one.

  A bulk run is a queue of `SpaceWorker` jobs, one per space. A person who named
  four and meant three needs to stop the fourth: a "stop everything" button
  throws away the three they meant to keep, and the run screen's Stop speaks for
  the whole queue.

  The catalogue is a temporary one, and the suite's queue performs nothing
  (`test_helper.exs`), so a job queued here waits where it was put and no case
  reads a site.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop
  alias ConfluencePhxMirror.Desktop.Jobs
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync.SpaceWorker
  alias Oban.Job

  setup do
    home = Path.join(System.tmp_dir!(), "cm-stop-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous =
      for key <- [:workspace_home, :desktop_credentials],
          do: {key, Application.get_env(:confluence_phx_mirror, key)}

    File.write!(Path.join(home, "settings.json"), JSON.encode_to_iodata!(%{"site" => nil}))

    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Desktop.Credentials.Memory)

    on_exit(fn ->
      Application.stop(:confluence_phx_mirror)

      for {key, value} <- previous, do: restore(key, value)

      File.rm_rf!(home)
    end)

    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  # A job in the queue, as a press would have left it: what this is about is the
  # queue, not the mirror.
  defp queue(space_key) do
    {:ok, job} =
      %{space_key: space_key, trigger: "a test"}
      |> SpaceWorker.new()
      |> Oban.insert()

    job
  end

  defp state(job), do: Repo.get!(Job, job.id).state

  test "stopping one space drops its job and leaves the others waiting" do
    stopped = queue("DS")
    kept = queue("LIMITED")

    assert {:ok, 1} = Jobs.stop_space("DS")

    assert state(stopped) == "cancelled"
    refute state(kept) == "cancelled"
  end

  test "the spaces screen is told which rows have something to stop" do
    queue("DS")

    assert Jobs.working() == MapSet.new(["DS"])
  end

  test "a space with nothing queued is not a stop that does nothing" do
    assert {:ok, 0} = Jobs.stop_space("NOT-QUEUED")
  end
end
