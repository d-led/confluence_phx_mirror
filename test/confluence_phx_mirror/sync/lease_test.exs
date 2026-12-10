defmodule ConfluencePhxMirror.Sync.LeaseTest do
  @moduledoc """
  The run this node is doing, as one state machine.

  A run is three facts — the lease row that keeps the site to one writer, the
  `sync_runs` row a screen reads, and the process doing the work — and they used
  to be kept by whichever process was in the call stack. A job cancelled from the
  dashboard killed that process without the code that gives the lease back, so
  the next press found the gate taken and finished "green" with no request made.

  These tests are about the messages: a second start is refused, a stop frees the
  gate at once, and a caller that dies takes its run with it.
  """

  use ConfluencePhxMirror.DataCase, async: false

  alias ConfluencePhxMirror.Confluence.{BlockingSource, EmptyListingSource}
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{Gate, SyncRun}
  alias ConfluencePhxMirror.TestConfig

  setup do
    Process.register(self(), :lease_test_listener)
    :ok
  end

  test "a second start while one run is in flight is refused" do
    %{caller: caller} = start_blocked_run()

    assert Sync.run(:snapshot) == {:error, :already_running}

    # The run was left blocked on purpose, which is what the refusal needed —
    # and it is stopped before the test ends. A process left registered under
    # its id is one the next test's stop would reach instead of its own run:
    # ids come from a sequence, and a rolled-back transaction issues the same
    # number again (the sandbox rolls every test back).
    assert {:ok, %SyncRun{status: "cancelled"}} = stop(caller, current_run_id())
  end

  test "a stop gives the lease back at once, so the next run does not wait it out" do
    %{caller: caller} = start_blocked_run()

    assert {:ok, %SyncRun{}} = Sync.cancel(current_run_id(), {:system, "test"})
    assert {:ok, %SyncRun{status: "cancelled"}} = Task.await(caller, 2_000)

    # The stop kills the work; the run's own process records the stop and gives
    # the lease back as it ends — no lease left for the next press to find.
    wait_until(fn -> not Gate.held?() end, "the lease is given back when the run stops")

    TestConfig.put(:source, EmptyListingSource)
    assert {:ok, %SyncRun{}} = Sync.run(:snapshot)
  end

  test "a caller that dies takes its run with it, and the lease with that" do
    TestConfig.put(:source, BlockingSource)
    parent = self()

    pid =
      spawn(fn ->
        Process.put(:"$callers", [parent | Process.get(:"$callers", [])])
        Sync.run(:snapshot, trigger: "a caller that will be killed")
      end)

    assert_receive {:slow_source_asked, _run_id}, 2_000

    Process.exit(pid, :kill)

    wait_until(fn -> not Gate.held?() end, "the lease is given back when the caller dies")
    wait_until(fn -> not running?() end, "the run row stops saying it is running")
  end

  defp start_blocked_run do
    TestConfig.put(:source, BlockingSource)

    caller = Task.async(fn -> Sync.run(:snapshot, trigger: "the test suite") end)

    assert_receive {:slow_source_asked, run_id}, 2_000

    %{caller: caller, run_id: run_id}
  end

  # Stopped, not abandoned: the caller is awaited so the run's own process has
  # recorded the stop — and ended — before the test does.
  defp stop(caller, run_id) do
    assert {:ok, %SyncRun{}} = Sync.cancel(run_id, {:system, "test"})
    Task.await(caller, 2_000)
  end

  defp current_run_id do
    Repo.one!(
      from run in SyncRun,
        where: run.status == "running",
        order_by: [desc: run.id],
        limit: 1
    ).id
  end

  defp running? do
    Repo.exists?(from run in SyncRun, where: run.status == "running")
  end

  defp wait_until(fun, message, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk(message)

      true ->
        # The transition happens in another process, and its only observable is
        # the effect it has on the row and the lease.
        receive do
        after
          20 -> wait_until(fun, message, tries - 1)
        end
    end
  end
end
