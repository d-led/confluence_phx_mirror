defmodule ConfluencePhxMirror.Sync.StopTest do
  @moduledoc """
  Stopping a run is a process exit, and the write boundary is what makes that
  safe: the version change that clears `details_synced_at` and the details
  themselves are transactions, so a stopped run leaves the page in the backlog
  rather than half written.
  """
  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.{Comment, Page}
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{Runs, SyncRun}

  # The demo snapshot, after a comment with a screenshot was left on page 1002
  # — and with the read of that page's comments blocking, so a stop can be
  # asked for while the page's new version is stored and its details are about
  # to be written.
  defmodule AskingSource do
    @behaviour ConfluencePhxMirror.Confluence.Source

    alias ConfluencePhxMirror.Confluence.CommentedSource

    @impl true
    defdelegate name(), to: CommentedSource
    @impl true
    defdelegate kind(), to: CommentedSource
    @impl true
    defdelegate spaces(opts), to: CommentedSource
    @impl true
    defdelegate pages(space_key, opts), to: CommentedSource
    @impl true
    defdelegate page(confluence_id, opts), to: CommentedSource
    @impl true
    defdelegate restrictions(confluence_id, opts), to: CommentedSource
    @impl true
    defdelegate space_permissions(space_key, opts), to: CommentedSource
    @impl true
    defdelegate group_members(group_name, opts), to: CommentedSource
    @impl true
    defdelegate user_status(account_id, opts), to: CommentedSource
    @impl true
    defdelegate attachments(confluence_id, opts), to: CommentedSource
    @impl true
    defdelegate changed_since(since, opts), to: CommentedSource
    @impl true
    defdelegate touched_since(since, opts), to: CommentedSource
    @impl true
    defdelegate attachment_data(attachment, opts), to: CommentedSource

    @impl true
    def comments(confluence_id, opts) when confluence_id in [1002, "1002"] do
      send(:persistent_term.get({__MODULE__, :test_process}), {:in_comments, self()})

      receive do
        :go -> CommentedSource.comments(confluence_id, opts)
      end
    end

    def comments(confluence_id, opts), do: CommentedSource.comments(confluence_id, opts)
  end

  setup do
    demo_snapshot!()
    :ok
  end

  test "cancelling exits the process doing the run on this node" do
    run = start_running_run()

    parent = self()

    pid =
      spawn(fn ->
        Runs.register(run.id)
        send(parent, :registered)
        Process.sleep(:infinity)
      end)

    assert_receive :registered
    ref = Process.monitor(pid)

    assert {:ok, cancelled} = Sync.cancel(run.id, {:system, "test"})
    assert cancelled.cancel_requested_at

    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}
    assert Repo.get!(SyncRun, run.id).cancel_requested_at
  end

  test "a run on another node or OS process is asked, not exited" do
    run = start_running_run()

    assert {:ok, _} = Sync.cancel(run.id, {:system, "test"})
    assert Repo.get!(SyncRun, run.id).cancel_requested_at
  end

  # An out-of-memory killer, a deploy, a stray `Process.exit/2`: none of them is
  # a person pressing Stop, and a row that says "stopped on request" blames one.
  test "a run whose process is killed is recorded as failed, not as a stop" do
    :persistent_term.put({AskingSource, :test_process}, self())
    on_exit(fn -> :persistent_term.erase({AskingSource, :test_process}) end)

    before = Runs.running()
    run_task = Task.async(fn -> Sync.run(:page, confluence_id: 1002, source: AskingSource) end)

    assert_receive {:in_comments, run_process}, 15_000
    run_id = started_run(before)

    Process.exit(run_process, :kill)

    assert {:error, message} = Task.await(run_task, 15_000)
    assert message =~ "killed"

    run = Repo.get!(SyncRun, run_id)
    assert run.status == "failed"
    assert run.cancel_requested_at == nil
    assert run.error =~ "killed"
  end

  # A process that dies with a reason nothing recognises is still a failure the
  # operator has to be able to read: the row says what the process said, not
  # "the sync process exited" and a truncated term.
  test "a run whose process dies with an unknown reason records that reason" do
    :persistent_term.put({AskingSource, :test_process}, self())
    on_exit(fn -> :persistent_term.erase({AskingSource, :test_process}) end)

    before = Runs.running()
    run_task = Task.async(fn -> Sync.run(:page, confluence_id: 1002, source: AskingSource) end)

    assert_receive {:in_comments, run_process}, 15_000
    run_id = started_run(before)

    # What a node going away gives: an exit reason with no meaning of its own.
    Process.exit(run_process, :noconnection)

    assert {:error, message} = Task.await(run_task, 15_000)
    assert message =~ "the sync process exited: :noconnection"

    run = Repo.get!(SyncRun, run_id)
    assert run.status == "failed"
    assert run.error =~ ":noconnection"
  end

  # An Erlang error arrives as the reason with its frames, and raised as it is it
  # keeps both — the row then says what went wrong rather than who exited.
  test "a run whose process dies with an Erlang error keeps that error" do
    :persistent_term.put({AskingSource, :test_process}, self())
    on_exit(fn -> :persistent_term.erase({AskingSource, :test_process}) end)

    before = Runs.running()
    run_task = Task.async(fn -> Sync.run(:page, confluence_id: 1002, source: AskingSource) end)

    assert_receive {:in_comments, run_process}, 15_000
    run_id = started_run(before)

    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)
    Process.exit(run_process, {:badarg, frames})

    assert {:error, message} = Task.await(run_task, 15_000)
    # Erlang's own words for `:badarg`, which is what the row then carries.
    assert message =~ "argument error"

    run = Repo.get!(SyncRun, run_id)
    assert run.status == "failed"
    assert run.error =~ "argument error"
  end

  test "a stop that lands while a page's details are being written leaves the page in the backlog" do
    :persistent_term.put({AskingSource, :test_process}, self())
    on_exit(fn -> :persistent_term.erase({AskingSource, :test_process}) end)

    before = Runs.running()
    run_task = Task.async(fn -> Sync.run(:page, confluence_id: 1002, source: AskingSource) end)

    assert_receive {:in_comments, run_process}, 15_000
    run_id = started_run(before)

    # What a cancel on another node does: the row is all it can touch.
    run = Repo.get!(SyncRun, run_id)

    {:ok, _asked} =
      run
      |> SyncRun.changeset(%{cancel_requested_at: DateTime.utc_now()})
      |> Repo.update()

    send(run_process, :go)

    assert {:ok, cancelled} = Task.await(run_task, 15_000)
    assert cancelled.id == run_id
    assert cancelled.status == "cancelled"

    # The page's new version is stored and marked stale; the details that were
    # about to be written — the comment, the mark — rolled back with it.
    page = Repo.get_by!(Page, confluence_id: 1002)
    assert page.details_synced_at == nil
    assert Repo.get_by(Comment, confluence_id: 7001) == nil

    # And the page is a backlog item, so the next run reads its details instead
    # of trusting the ones that never arrived.
    assert 1002 in Mirror.pages_awaiting_details(10)
  end

  defp start_running_run do
    {:ok, run} =
      %SyncRun{}
      |> SyncRun.changeset(%{
        source: "confluence-demo",
        mode: "snapshot",
        status: "running",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()

    run
  end

  # A row another process left running is not this test's business: a test reads
  # the run it started, and says so when it started more than one.
  defp started_run(before) do
    case Runs.running() -- before do
      [run_id] -> run_id
      other -> flunk("expected exactly one new run, found #{inspect(other)}")
    end
  end

  # The run a press cancels is not the process that answered the request: it is
  # the child doing the reading (see `run_work/4`), and it is in the middle of a
  # page when the press lands. The press has to reach that child and stop it
  # where it stands — not at the next page boundary, which is what a run that is
  # stuck in one call never reaches.
  test "a cancel reaches the process doing the run and stops it where it stands" do
    :persistent_term.put({AskingSource, :test_process}, self())
    on_exit(fn -> :persistent_term.erase({AskingSource, :test_process}) end)

    before = Runs.running()
    run_task = Task.async(fn -> Sync.run(:page, confluence_id: 1002, source: AskingSource) end)

    assert_receive {:in_comments, _reading}, 15_000
    run_id = started_run(before)
    assert [{work, _value}] = Registry.lookup(Runs, run_id)
    ref = Process.monitor(work)

    assert {:ok, _asked} = Sync.cancel(run_id, {:system, "test"})

    assert_receive {:DOWN, ^ref, :process, ^work, :shutdown}, 5_000
    assert {:ok, cancelled} = Task.await(run_task, 15_000)
    assert cancelled.status == "cancelled"
  end

  # `:shutdown` is a request, and a process that traps exits can ignore it — a
  # stop that only asks is a press that does nothing. So the stop watches, and
  # takes down what is still there after the grace, exactly as a supervisor does.
  test "a process that ignores the request to stop is killed" do
    run = start_running_run()

    parent = self()

    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        Runs.register(run.id)
        send(parent, :registered)
        Process.sleep(:infinity)
      end)

    assert_receive :registered
    ref = Process.monitor(pid)

    assert Runs.stop(run.id, 10) == :stopped
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000
  end
end
