defmodule ConfluencePhxMirror.Sync.Gate do
  @moduledoc """
  One run at a time — across triggers, and across nodes.

  A snapshot, the hourly schedule, a webhook, a space refresh and `mix
  confluence.sync` all end up in `Sync.run/2`, and two of them copying the same
  pages is wasted work at best and a half-written page at worst. Oban's uniques
  cover one queue and one node; this covers the mirror.

  The claim is a row (`sync_gate`) taken by whoever starts a run, and it holds a
  *lease* rather than a lock. A lease because a Postgres session lock belongs to
  a connection, and a mirror is not one connection: it has a pool, two Machines,
  and deploys that kill what they cannot see. A lease says "this run was alive at
  this moment"; whoever holds the row renews it as it works, and a run whose
  lease lapsed is by definition no longer alive. That is what makes an abandoned
  run recognisable (`Sync.abandon_abandoned_runs/0`) instead of leaving a
  `running` row nobody can explain.

  Every statement is short and atomic, so a claim needs no transaction and no
  second connection.
  """

  import Ecto.Query

  alias ConfluencePhxMirror.Repo

  # A lease short enough that a crashed node or a killed deploy frees the gate
  # within a minute and a half — which is also how long an abandoned run can
  # look alive. It is renewed by a heartbeat that runs for exactly as long as
  # the claiming process does, so a healthy run never gets near the end of it,
  # and a run never has to remember to say it is alive (the details pass is
  # three requests per page and flushes no progress at all).
  @lease_seconds 90
  @heartbeats_per_lease 3

  @typedoc "The caller's own result, or the news that someone else holds the gate."
  @type result(result) :: {:ok, result} | {:error, :already_running}

  @doc """
  Runs `fun` while holding the gate, or answers `{:error, :already_running}`.

  `fun` receives its owner token, which is what `renew/1` uses: the token is the
  claim, and a renew with someone else's token changes nothing.
  """
  @spec exclusive((owner :: String.t() -> result)) :: result(result) when result: term()
  def exclusive(fun) do
    owner = Ecto.UUID.generate()

    if claim(owner) do
      heartbeat = keep_alive(owner)

      try do
        {:ok, fun.(owner)}
      after
        stop_sharing(heartbeat)
        release(owner)
      end
    else
      {:error, :already_running}
    end
  end

  # The claim renews itself for as long as the process that made it is alive,
  # and stops when that process exits. A lease that depends on the workload
  # remembering to renew it is a lease that lapses in the middle of the one
  # phase nobody thought about; this one cannot be forgotten.
  #
  # Linked, not merely started: a heartbeat that can no longer renew — the
  # statement errored, or the row is not ours any more — takes the run down with
  # it. Unlinked, it died quietly, the lease lapsed ninety seconds later while
  # the run kept writing pages, and the next run claimed the gate and wrote the
  # same ones. A run that cannot say it is alive must stop being a run.
  @doc "Starts the heartbeat that keeps `owner`'s claim alive until it is stopped."
  @spec keep_alive(String.t()) :: {:ok, pid()}
  def keep_alive(owner) do
    claimant = self()

    Task.start_link(fn ->
      ref = Process.monitor(claimant)
      beat(owner, ref)
    end)
  end

  defp beat(owner, ref) do
    receive do
      :stop -> :ok
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      heartbeat_ms() ->
        case renew(owner) do
          :ok ->
            beat(owner, ref)

          {:error, reason} ->
            # Raised here on purpose: the link carries it to the run, whose
            # own writes are the thing that must not continue.
            raise "the sync gate is no longer held by this run (#{inspect(reason)}); " <>
                    "stopping it rather than writing pages nobody owns"
        end
    end
  end

  defp stop_sharing({:ok, pid}) do
    send(pid, :stop)
    :ok
  end

  @doc "Whether the gate is currently claimed by a run that is still alive."
  @spec held?() :: boolean()
  def held? do
    now = now()

    Repo.exists?(
      from(g in "sync_gate",
        where: g.id and not is_nil(g.expires_at) and g.expires_at > ^now
      )
    )
  end

  @doc """
  Drops the lease, whoever holds it, without asking whether it looks alive.

  A lease outlives the process that took it: quitting the app mid-job leaves a
  row that reads "held" until `expires_at` passes, and a tool that is starting up
  has no predecessor alive to own it. The restart should not spend a minute
  pretending a run is going, so it calls this — and only a process that knows it
  is the only one may: on a deployment, where two nodes share a catalogue, a
  lease is the thing keeping them apart, and taking it away is how two syncs
  become one catalogue with two writers.

  The tool is one process on one port over one catalogue, which is what makes it
  safe there.
  """
  @spec release_abandoned() :: non_neg_integer()
  def release_abandoned do
    {rows, _no_returning} =
      from(g in "sync_gate", where: not is_nil(g.owner))
      |> Repo.update_all(set: [owner: nil, expires_at: nil])

    rows
  end

  @doc """
  Pushes the lease forward for the run that owns the gate.

  Called by the heartbeat `exclusive/1` starts, on every progress flush would
  also be fine but is not needed: a claim is only worth anything if it keeps
  saying "alive", and this makes it say so without the workload's help.

  Answers `{:error, :lapsed}` when no row carries this owner — our claim is gone,
  taken by the next run or expired — and `{:error, reason}` when the statement
  itself failed. Either way the heartbeat stops the run (`beat/2`).
  """
  @spec renew(String.t() | nil) :: :ok | {:error, :lapsed | term()}
  def renew(nil), do: :ok

  def renew(owner) do
    {renewed, _} =
      from(g in "sync_gate", where: g.owner == ^owner)
      |> Repo.update_all(set: [expires_at: expires_at()])

    if renewed == 1, do: :ok, else: {:error, :lapsed}
  end

  # One statement decides it: the insert wins on a free or lapsed row, and does
  # nothing while a live lease is held by someone else.
  @doc "Takes the lease for `owner`, or answers false when a live claim holds it."
  @spec claim(String.t()) :: boolean()
  def claim(owner) do
    %{num_rows: rows} =
      Repo.query!(
        """
        INSERT INTO sync_gate (id, owner, expires_at) VALUES (true, $1, $2)
        ON CONFLICT (id) DO UPDATE SET owner = $1, expires_at = $2
        WHERE sync_gate.expires_at IS NULL OR sync_gate.expires_at < $3
        RETURNING id
        """,
        [owner, expires_at(), now()]
      )

    rows == 1
  end

  @doc "Gives `owner`'s claim back; someone else's claim is left alone."
  @spec release(String.t()) :: :ok
  def release(owner) do
    from(g in "sync_gate", where: g.owner == ^owner)
    |> Repo.update_all(set: [owner: nil, expires_at: nil])

    :ok
  end

  defp expires_at, do: DateTime.add(now(), lease_seconds(), :second)

  defp heartbeat_ms, do: div(lease_seconds() * 1000, @heartbeats_per_lease)

  defp lease_seconds do
    :confluence_phx_mirror
    |> Application.get_env(:sync, [])
    |> Keyword.get(:gate_lease_seconds, @lease_seconds)
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
