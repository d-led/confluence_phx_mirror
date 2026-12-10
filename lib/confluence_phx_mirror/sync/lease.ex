defmodule ConfluencePhxMirror.Sync.Lease do
  @moduledoc """
  The lease of one run, watched by a process of its own.

  `Sync.Gate` answers "may this run start"; this answers the question after it —
  "and if the process that asked for the run disappears, who gives the lease
  back?". The caller used to, from an `after`, which a job cancelled from the
  dashboard never reaches: Oban kills the process, the `sync_runs` row stays
  `running`, and the lease stays claimed until it lapses ninety seconds later.
  The next press then found the gate taken — and until `SnapshotWorker` learned
  to wait, it read "completed" having made no request at all.

  So the lease is watched. The watcher holds the owner token and nothing else, it
  is not linked to the run, and it gives the lease back on the first of two
  messages: the run saying it is done, or the process that started it dying.
  """

  use GenServer

  @doc """
  Watches `owner`'s claim on `gate`, on behalf of the calling process.

  The watcher is started *unlinked* and monitors the caller: a run that is
  cancelled by killing its process is exactly the case this exists for.
  """
  @spec watch(module(), String.t()) :: {:ok, pid()} | {:error, term()}
  def watch(gate, owner) do
    # `GenServer.start` does not carry `$callers` the way `spawn_link` does, and
    # the sandbox reads that list to answer "whose work is this?" — the watcher
    # writes a row when the caller dies, in a test as much as in production.
    GenServer.start(__MODULE__, {gate, owner, self(), Process.get(:"$callers", [])})
  end

  @doc "The run ended: gives the lease back and stops watching."
  @spec done(pid() | nil) :: :ok
  def done(nil), do: :ok

  def done(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _already_gone -> :ok
  end

  @doc "Tells the watcher which `sync_runs` row it is guarding."
  @spec run_started(pid(), integer()) :: :ok
  def run_started(pid, run_id), do: GenServer.cast(pid, {:run, run_id})

  @impl true
  def init({gate, owner, claimant, callers}) do
    Process.put(:"$callers", [claimant | callers])
    Process.monitor(claimant)
    {:ok, %{gate: gate, owner: owner, run_id: nil}}
  end

  @impl true
  def handle_cast({:run, run_id}, state), do: {:noreply, %{state | run_id: run_id}}

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    # The process that asked for the run is gone without recording it: the row
    # says `running` and nobody is reading the site. Both are this watcher's to
    # settle, and they are settled before it stops.
    ConfluencePhxMirror.Sync.run_lost(state.run_id)
    {:stop, :normal, state}
  end

  def handle_info(_late, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{gate: gate, owner: owner}) do
    gate.release(owner)
  end
end
