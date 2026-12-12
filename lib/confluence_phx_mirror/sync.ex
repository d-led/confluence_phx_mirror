defmodule ConfluencePhxMirror.Sync do
  @moduledoc """
  The ingestion pipeline.

  A sync has three jobs:

    1. **upsert** spaces and pages (identity, metadata, storage format),
    2. **render** each page's `export_view`, rewrite links and extract labels,
       links and search text,
    3. **mirror attachments** into the blob store and comments into Postgres.

  Every run is recorded as a `SyncRun` and audited. A failing page does not
  abort the run; it is collected as a per-page error and the run ends
  `partial`, so one broken macro can never take the whole mirror down.
  """

  import Ecto.Query
  require Logger

  alias ConfluencePhxMirror.Accounts
  alias ConfluencePhxMirror.Accounts.Admins
  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Blobs.{Key, Store}
  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Confluence.Traffic
  alias ConfluencePhxMirror.Metrics
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.{Attachment, Comment, Page, Space}
  alias ConfluencePhxMirror.Notifications
  alias ConfluencePhxMirror.PageUpdates
  alias ConfluencePhxMirror.Publishing
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sites
  alias ConfluencePhxMirror.SiteSettings
  alias Oban.Job

  alias ConfluencePhxMirror.Sync.{
    DynamicContent,
    Emoticons,
    Gate,
    History,
    Lease,
    Log,
    PageProperties,
    Relink,
    Renderer,
    Runs,
    SpaceScope,
    Stop,
    SyncRun
  }

  # Named because `request_people/1` queues it; a sibling module's short name is
  # not an implicit alias inside this one.
  alias ConfluencePhxMirror.Sync.PeopleWorker

  @type mode :: :snapshot | :incremental | :space | :page | :people
  @type report :: {:ok, SyncRun.t()}

  # Screens that watch a run subscribe here. A run's row moves many times a
  # second while it works, and a screen that polled for it would show every
  # phase up to a poll interval late.
  @runs_topic "sync:runs"

  @doc """
  Tells the calling process when a run starts, moves or ends.

  The message is `{:sync_run_changed, run_id}`: the row is the state, so a
  reader asks for it again rather than trusting what was pushed.
  """
  @spec subscribe_runs() :: :ok | {:error, term()}
  def subscribe_runs do
    Phoenix.PubSub.subscribe(ConfluencePhxMirror.PubSub, @runs_topic)
  end

  @doc """
  Tells the subscribers of `subscribe_runs/0` that this run's row has changed.

  Anyone who writes a run row outside this module — a migration, a test, the
  next feature with its own runs — calls this, or the screens watching it go
  stale until their next heartbeat.
  """
  @spec announce(integer() | SyncRun.t()) :: :ok
  def announce(%SyncRun{id: run_id}), do: announce(run_id)

  def announce(run_id) do
    Phoenix.PubSub.broadcast(ConfluencePhxMirror.PubSub, @runs_topic, {:sync_run_changed, run_id})
    :ok
  end

  # ---------------------------------------------------------------------------
  # Public entry points
  # ---------------------------------------------------------------------------

  @doc """
  Runs a sync and records it.

  Options:

    * `:confluence_id` – required for `:page`
    * `:space_key` – required for `:space`
    * `:since` – for `:incremental`, defaults to one sync interval ago
    * `:actor` – audit actor, defaults to the system
    * `:trigger` – why the run happened, in words: "the hourly schedule",
      "the admin dashboard, by jane@acme.com"
    * `:source` – upstream source module, defaults to the configured one
    * `:job_id` – the Oban job that asked for this run, so the admin jobs page
      can show a job's progress and its log; absent for `mix confluence.sync`

  The lease, the row and the work belong to the run — and the lease is watched
  by `Sync.Lease`, so a process that dies without returning (a job cancelled
  from the dashboard) gives the gate back instead of leaving the next press to
  find it taken.
  """
  @spec run(mode(), keyword()) ::
          report() | {:error, :already_running} | {:error, :paused} | {:error, String.t()}
  def run(mode, opts \\ []) do
    gate = Keyword.get(opts, :gate, Gate)

    if Settings.sync_paused?() do
      # Refused before a row is written and before the source is asked: a paused
      # mirror makes no calls, and a run that did not happen is not a failure to
      # report. The workers turn this into a wait (see `paused_wait/0`).
      {:error, :paused}
    else
      # A `running` row whose owner is gone is not a run in flight. Clear those
      # before taking the lock, because while we hold it we cannot tell ours from
      # anyone else's.
      abandon_abandoned_runs()
      owner = Ecto.UUID.generate()

      if gate.claim(owner) do
        with_lease(gate, owner, fn lease ->
          run_locked(mode, Keyword.put(opts, :on_start, &Lease.run_started(lease, &1)))
        end)
      else
        {:error, :already_running}
      end
    end
  end

  defp with_lease(gate, owner, run) do
    heartbeat = start_heartbeat(gate, owner)
    {:ok, lease} = Lease.watch(gate, owner)

    try do
      case run.(lease) do
        {:ok, _run} = done ->
          # The run just moved the mirror: publish the totals now, rather than
          # leaving it to the poller's next tick. A run that changed nothing
          # publishes the same numbers, which costs one point on a chart.
          Metrics.publish()

          done

        other ->
          other
      end
    after
      Lease.done(lease)
      stop_heartbeat(heartbeat)
    end
  end

  # A gate that keeps no heartbeat is a caller that already owns the mirror (a
  # test): nothing renews a lease nobody else can see.
  defp start_heartbeat(gate, owner) do
    if function_exported?(gate, :keep_alive, 1) do
      {:ok, pid} = gate.keep_alive(owner)
      pid
    end
  end

  defp stop_heartbeat(nil), do: :ok
  defp stop_heartbeat(pid), do: send(pid, :stop)

  @doc """
  Queues a job that will read the site.

  While the mirror is paused nothing it queues can run, so a request that arrives
  meanwhile says the same thing as the job already waiting: "look at this again
  when the pause ends". It joins that job instead of adding one behind it, which
  keeps the queue one row per page or space however long the pause lasts.

  Coalescing loses nothing precisely because nothing is read: the job that
  survives reads the page, space or group as it stands when it finally runs,
  whatever the requests it absorbed had to say. An unserialised window of this
  kind would be wrong in the ordinary case — an event arriving while a run holds
  the page may be about a change that run will not see — so a mirror that is not
  paused keeps each worker's own uniqueness period.

  Returns what `Oban.insert/1` returns. For a coalesced request the job is the
  one already in the queue, with `conflict?: true`.
  """
  @spec enqueue(module(), map(), keyword()) :: {:ok, Job.t()} | {:error, term()}
  def enqueue(worker, args, opts \\ []) do
    worker.new(args, coalescing(opts))
    |> Oban.insert()
  end

  defp coalescing(opts) do
    if Settings.sync_paused?() do
      Keyword.update(opts, :unique, [period: :infinity], &Keyword.put(&1, :period, :infinity))
    else
      opts
    end
  end

  @doc """
  Queues a read of who the site says is in which group, and of each account's own
  status — no page, no body.

  What an administrator asks when somebody left a group, joined one, was made an
  administrator, or was switched off upstream, and the hours until the next
  scheduled pull are too long. `trigger` says who asked, the way every run's log
  names its cause.
  """
  @spec request_people(String.t()) :: {:ok, Job.t()} | {:error, term()}
  def request_people(trigger) when is_binary(trigger) do
    enqueue(PeopleWorker, %{"trigger" => trigger})
  end

  @doc """
  What a job should do when the mirror is paused: come back later.

  A snooze keeps the job (and its place in the queue) instead of failing it, and
  does not spend an attempt — a pause of an hour must not turn into a `discarded`
  job that a resume then never repairs.
  """
  @spec paused_wait() :: {:snooze, pos_integer()}
  def paused_wait, do: {:snooze, 300}

  # One request per run, before any content: what the site calls itself and how
  # it spells its language. A source with no site, or a site that will not say,
  # changes nothing — a title is not worth failing a run over.
  defp read_site_settings(source, run) do
    if function_exported?(source, :site_settings, 1) do
      case source.site_settings([]) do
        {:ok, settings} ->
          if SiteSettings.put(settings) == :changed do
            Log.add(:info, "the site's own configuration changed: #{describe(settings)}",
              sync_run_id: run.id
            )
          end

          :ok

        {:error, :not_supported} ->
          :ok

        {:error, reason} ->
          Log.add(:warn, "could not read the site's own configuration: #{inspect(reason)}",
            sync_run_id: run.id
          )

          :ok
      end
    end
  end

  defp describe(settings) do
    [
      settings[:title] && "title #{inspect(settings[:title])}",
      settings[:locale] && "language #{settings[:locale]}",
      settings[:timezone] && "time zone #{settings[:timezone]}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp run_locked(mode, opts) do
    source = Keyword.get(opts, :source, Source.source())
    actor = Keyword.get(opts, :actor, {:system, "sync"})
    trigger = Keyword.get(opts, :trigger)
    # One mirror holds one site's content; never let a sync write across sites.
    Sites.verify!()
    run = start_run(source, mode, actor, trigger, opts)

    if tell = opts[:on_start], do: tell.(run.id)

    # The loops ask the row whether someone asked them to stop.
    opts = Keyword.put(opts, :run_id, run.id)

    Logger.info("sync started",
      sync_run_id: run.id,
      mode: mode_to_string(mode),
      source: source_label(source),
      trigger: trigger
    )

    Log.current_run(run.id)

    Log.add(:info, "started a #{mode} sync of #{source_label(source)}",
      sync_run_id: run.id,
      trigger: trigger
    )

    read_site_settings(source, run)

    # The work answers with what it did, with what stopped it, or with what
    # broke it. Nothing is raised on the way out: a stop and a crash are two
    # terms of one result, and the run's row is where they are recorded.
    case run_work(mode, source, opts, run) do
      {:ok, stats, errors} ->
        finish_run(run, stats, errors, actor, trigger)

      {:stopped, reason} ->
        finish_stopped(run, reason, actor, trigger)

      {:failed, message, stacktrace} ->
        fail_run(run, message, stacktrace, trigger)

        Logger.error("sync failed",
          sync_run_id: run.id,
          mode: mode_to_string(mode),
          source: source_label(source),
          reason: message
        )

        {:error, message}
    end
  end

  defp source_label(source) do
    if function_exported?(source, :name, 0), do: source.name(), else: inspect(source)
  end

  # The work runs in a child of the process that owns the run row, not in it:
  # the row, the audit entry and the gate have to outlive the work being
  # stopped. A cancel exits this child (see `Runs.stop/1`), which is immediate
  # and can land anywhere. What makes that safe is the write boundary:
  #
  #   * a page's version change stores the new body and clears
  #     `details_synced_at` in one transaction, so an interrupted detail pass is
  #     simply a page the backlog reads again — never a page claiming details
  #     that were not written;
  #   * the details of a page (text, links, comments, that same mark) are one
  #     transaction too, and they check for a stop before writing, so they land
  #     whole or not at all;
  #   * blob files are named by page, attachment and filename, so a file written
  #     by work that rolled back is reused, not duplicated.
  defp run_work(mode, source, opts, run) do
    parent = self()
    tag = make_ref()

    # The work is *linked* to the process that asked for it. Unlinked, a run
    # outlives the job (or the request) that started it: cancelling the job then
    # leaves a process reading the site for hours behind a `running` row nobody
    # can explain — and every page job that arrives meanwhile waits for or
    # stands down from a run that has no job and no owner. The link runs both
    # ways, so this process traps exits while the work is alive: a crash in the
    # work has to arrive as news it can record, not as its own death.
    previous_trap = Process.flag(:trap_exit, true)

    pid = spawn_link(fn -> work(parent, tag, mode, source, opts, run) end)

    ref = Process.monitor(pid)

    try do
      await(pid, ref, tag)
    after
      Process.demonitor(ref, [:flush])
      flush_exit(pid)
      Process.flag(:trap_exit, previous_trap)
    end
  end

  # The work itself, in the spawned process: it registers as the run's owner,
  # does the sync, and answers once — then unlinks, so the caller's fate is no
  # longer its business.
  defp work(parent, tag, mode, source, opts, run) do
    # `$callers` is what the Ecto sandbox (and anything else that asks
    # "whose work is this?") reads; a spawned process has to inherit it by
    # hand, which is also what makes the child's database work legal in a
    # test that owns the sandbox.
    Process.put(:"$callers", [parent | Process.get(:"$callers", [])])
    Log.current_run(run.id)
    Logger.metadata(sync_run_id: run.id)
    Runs.register(run.id)

    check_cancelled!(opts)

    answer = work_answer(mode, source, opts)

    # Unlinked before the answer is sent: from here the caller's fate is not
    # this process's business, and a link left standing would send it an
    # exit it has no use for.
    Process.unlink(parent)
    send(parent, {tag, answer})
  end

  defp work_answer(mode, source, opts) do
    case do_run(mode, source, opts) do
      {:ok, stats, errors} ->
        {stats, errors} = reconcile_accounts(mode, source, stats, errors, opts)
        {:ok, stats, errors}

      # A source that refused answers with the failure or the stop it is;
      # nothing on that path raises.
      {:error, message} ->
        {:failed, message, []}

      {:stopped, reason} ->
        {:stopped, reason}
    end
  end

  # The caller waits for the one answer the work sends, or for the news that it
  # died.
  defp await(pid, ref, tag) do
    receive do
      {^tag, {:ok, stats, errors}} ->
        {:ok, stats, errors}

      {^tag, {:failed, message, stacktrace}} ->
        {:failed, message, stacktrace}

      {^tag, {:stopped, reason}} ->
        {:stopped, reason}

      # The work died linked: no answer is coming. A stop is a reason of its
      # own (`Stop.asked/1` reads it, `:shutdown` included, which is how OTP
      # asks); everything else is a crash, and a crash is not a person's
      # press — `:killed` is an out-of-memory killer or a stray
      # `Process.exit/2`, and `:normal` is work that ended without a word.
      {:EXIT, ^pid, reason} ->
        died(reason)

      # The safety net for the one window the link cannot cover: work that
      # unlinked itself and died before answering.
      {:DOWN, ^ref, :process, ^pid, reason} ->
        died(reason)
    end
  end

  # An exit already queued while this process was trapping is a message, not a
  # signal; by the time it is drained the link is gone, so none can follow.
  defp flush_exit(pid) do
    receive do
      {:EXIT, ^pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp died(reason) do
    # A stop is not a death: the work ended because it was told to, and the
    # reason is the term `Stop.now/1` put on the link.
    case Stop.asked(reason) do
      nil -> crashed(reason)
      stop -> {:stopped, stop}
    end
  end

  # A crash is a failure, and a failure is a term the run's row records: the
  # message for the reader, the frames for whoever looks later.
  defp crashed(:killed),
    do: {:failed, "the sync was killed before it finished — it was not asked to stop", []}

  defp crashed(:normal),
    do: {:failed, "the sync process ended without saying what it did", []}

  # The work died with an exception as its reason: the message is what it said,
  # and the frames are kept beside it.
  defp crashed({exception, stacktrace}) when is_exception(exception),
    do: {:failed, Exception.message(exception), stacktrace}

  # An Erlang error (a bad argument to a BIF, an `:ets` miss) arrives as the
  # reason itself with its frames, and it has no message of its own — the
  # banner `Exception` prints for it is the closest thing, and the frames
  # travel beside it so the run's record can say where.
  defp crashed({reason, stacktrace}) when is_list(stacktrace),
    do: {:failed, Exception.format_banner(:error, reason), stacktrace}

  defp crashed(other),
    do:
      {:failed,
       "the sync process exited: " <>
         inspect(other, limit: :infinity, printable_limit: :infinity), []}

  # ---------------------------------------------------------------------------
  # One run at a time, and stopping one
  # ---------------------------------------------------------------------------

  @abandoned "this run stopped before it finished: the programme running it went away, " <>
               "which is what closing the app does"

  # The modes that read the whole site, as opposed to one space or one page.
  @whole_site_modes ~w(snapshot incremental)

  @doc """
  Stops a running sync.

  The request is recorded on the row first, because that is the only signal a
  run on another node or in `mix confluence.sync` can see. When the run is on
  this node the process doing the work is exited as well, so the stop is
  immediate rather than "after the next page": the page in flight is one
  transaction and rolls back, and the run ends `cancelled` with the pages it
  already wrote.

  Returns `{:error, :not_running}` when there is nothing to stop — a run that
  already finished, or one that never started.
  """
  @spec cancel(Ecto.UUID.t() | integer(), Audit.actor()) ::
          {:ok, SyncRun.t()} | {:error, :not_running}
  def cancel(run_id, actor) do
    run_id = cancel_id(run_id)

    # The exit first, the row second: the work stops now, and the transaction it
    # was in is already rolling back by the time the row is written. The row is
    # still the record — and still the only signal a run elsewhere can see.
    stopped = Runs.stop(run_id)

    case Repo.get(SyncRun, run_id) do
      %SyncRun{status: "running"} = run ->
        {:ok, run} =
          run
          |> SyncRun.changeset(%{cancel_requested_at: now()})
          |> Repo.update()

        Log.add(:warn, cancel_message(stopped),
          sync_run_id: run.id,
          by: actor_name(actor)
        )

        {:ok, run}

      %SyncRun{} = run when stopped == :stopped ->
        # The process was ours and is gone; its parent is recording the outcome.
        {:ok, run}

      _finished_or_missing ->
        {:error, :not_running}
    end
  end

  defp cancel_message(:stopped), do: "cancellation requested: stopping the run now"

  defp cancel_message(:elsewhere),
    do:
      "cancellation requested, stopping at the next page (the run is on another node or process)"

  # The dashboard sends the id it rendered, which arrives as a string.
  defp cancel_id(id) when is_integer(id), do: id

  defp cancel_id(id) do
    case Integer.parse(to_string(id)) do
      {parsed, ""} -> parsed
      _ -> id
    end
  end

  @doc """
  Whether a run that covers the whole site is in flight — a snapshot or an
  incremental pull, as opposed to one space or one page.

  A job that exists to read a single space has nothing to do while the whole site
  is being read: the run is reading that space too. Asking is what lets such a
  job stand down instead of waiting for a turn that will not come.
  """
  @spec whole_site_running?() :: boolean()
  def whole_site_running? do
    Repo.exists?(from r in SyncRun, where: r.status == "running" and r.mode in ^@whole_site_modes)
  end

  @doc """
  What a job that reads one space or one page should do when a sync is already in
  flight: wait.

  A wait, always — never a stand-down. Standing down was written for a queue of a
  hundred and forty jobs snoozing through one stuck snapshot, but it buys a tidy
  queue with a lost edit: the webhook said a page changed, the whole-site run may
  already have passed that page, and a cancelled job is never retried. A snooze
  costs one row per page (the workers coalesce), and the edit is read when the
  big run is done.
  """
  @spec wait_or_stand_down() :: {:snooze, pos_integer()}
  def wait_or_stand_down do
    if whole_site_running?(), do: {:snooze, 60}, else: {:snooze, 30}
  end

  @doc """
  The run the overview draws as being in flight: the newest row still marked
  `running`, or `nil`.

  The rule lives in `Sync.History` with the rest of the record; the screen asks
  the context, never the subcontext.
  """
  @spec current_run() :: SyncRun.t() | nil
  defdelegate current_run(), to: History, as: :current

  @doc "The newest runs, as many as a screen has room for."
  @spec recent_runs(pos_integer()) :: [SyncRun.t()]
  defdelegate recent_runs(limit), to: History, as: :window

  @doc "The newest run that read the site — `succeeded` or `partial`."
  @spec last_successful_run() :: SyncRun.t() | nil
  defdelegate last_successful_run(), to: History, as: :last_successful

  @doc """
  Settles a lease nobody is holding, so the launch after a closed window does not
  wait it out.

  Only a process that knows it is alone may call this: on a deployment the lease
  is what keeps two nodes from writing one catalogue.
  """
  defdelegate release_orphaned_lease(), to: Gate, as: :release_abandoned

  @doc """
  Marks `running` rows as failed when no one holds the sync lock.

  A run outlives its row only while its node holds the advisory lock (see
  `Sync.Gate`), so a free lock plus a running row means the node that owned it
  died — a deploy, an OOM kill, a Machine going away. Saying so beats leaving a
  run that looks busy forever, and beats a timeout that would have to guess.

  The job of such a run is cancelled with it, and so is any job left `executing`
  while the lock is free — but only a job that runs under the lock, because that
  is the whole of the evidence: holding the lock is how a job proves it is
  alive, and a synchronised worker that is not holding it has nothing behind its
  row. Oban's own rescuer cannot help promptly — it may not, since a long
  listing is not a dead node (see `config/config.exs`) — and an `executing` job
  keeps its uniqueness, which turns the next scheduled pull away for as long as
  it stays stuck.

  A sweep and a trash pass are on the same queue and take no lock, because they
  are not a sync: they copy nothing and ask one question. Reading their silence
  as death cancelled every sweep a minute after it started. Their liveness is
  Oban's business (six hours of silence is past any sweep) or an administrator's
  cancellation.

  A verify pass does take the lock — it asks the whole site what it lists, which
  is longer than a sweep and, unlike a sweep, must not run beside a sync — so it
  is judged by it like a run. That is what killed the job production lost six
  hours to: a pass whose node died stayed `executing`, and its uniqueness turned
  every later schedule away until Oban's lifeline noticed.

  Returns how many runs it closed.
  """
  # A job that has only just started has not taken the lock yet, so give it a
  # moment before reading silence as death.
  @gate_grace_seconds 60

  @spec abandon_abandoned_runs(non_neg_integer()) :: non_neg_integer()
  def abandon_abandoned_runs(grace_seconds \\ @gate_grace_seconds) do
    if Gate.held?() do
      0
    else
      runs = from(r in SyncRun, where: r.status == "running") |> Repo.all()
      Enum.each(runs, &abandon_run/1)
      release_orphaned_jobs(grace_seconds)
      length(runs)
    end
  end

  @doc false
  # One run whose process went away without recording it. `Sync.Lease` watches
  # for exactly this, and the row is closed the same way a sweep closes one it
  # finds: the run was abandoned, and the record says what is known about it.
  @spec run_lost(integer() | nil) :: :ok
  def run_lost(nil), do: :ok

  def run_lost(run_id) do
    case Repo.get(SyncRun, run_id) do
      %SyncRun{status: "running"} = run -> abandon_run(run)
      _finished_or_missing -> :ok
    end

    :ok
  end

  # The workers that take the lock themselves, and therefore the only jobs the
  # sweep may judge. Adding a worker to this list says "a free lock means my
  # process is gone"; leaving one out says "I run beside the lock, and may".
  @synchronised_workers [
    ConfluencePhxMirror.Sync.PageWorker,
    ConfluencePhxMirror.Sync.PeopleWorker,
    ConfluencePhxMirror.Sync.ReconcileWorker,
    ConfluencePhxMirror.Sync.SnapshotWorker,
    ConfluencePhxMirror.Sync.SpaceWorker
  ]

  # The grace is for a sweep that runs *while* a job may be starting up. A
  # process that has just begun, having dropped the lease of the one before it,
  # knows nothing of its own is executing: there it is zero, and the interrupted
  # job is settled now rather than a minute later.
  defp release_orphaned_jobs(grace_seconds) do
    cutoff = DateTime.add(DateTime.utc_now(), -grace_seconds, :second)
    # Oban records a worker as its module name without the `Elixir.` prefix.
    workers = Enum.map(@synchronised_workers, &inspect/1)

    from(j in Job,
      where: j.queue == "sync" and j.state == "executing" and j.attempted_at < ^cutoff,
      where: j.worker in ^workers
    )
    |> Repo.all()
    |> Enum.each(fn job ->
      :ok = Oban.cancel_job(job)

      Log.add(
        :warn,
        "sync job #{job.id} was left running by a process that is gone; cancelled it"
      )
    end)
  end

  defp abandon_run(run) do
    reason = abandoned_reason(run)

    {:ok, run} =
      run
      |> SyncRun.changeset(%{status: "failed", finished_at: now(), error: reason})
      |> Repo.update()

    Log.add(:warn, "sync #{run.id} was abandoned: #{reason}", sync_run_id: run.id)
    Audit.log(Audit.system_actor(), SyncRun.audit_event_abandoned(run))
  end

  # A run that stopped cannot say why, so the row says what is known: the
  # process is gone, and how long the row had been silent before anyone noticed
  # — an hour of silence and a deploy are different incidents, and until now
  # both read as the same sentence.
  defp abandoned_reason(%SyncRun{updated_at: nil}), do: @abandoned

  defp abandoned_reason(run) do
    quiet_seconds = max(DateTime.diff(now(), run.updated_at, :second), 0)
    "#{@abandoned} (#{quiet_seconds}s without progress)"
  end

  # A run that was told to stop, whatever told it: a person's press, a paused
  # mirror, or a site that asked to be left alone. The pages already written
  # stay — every one of them was its own transaction — and the row says which of
  # the three it was, in the words `Stop` gives it.
  #
  # A refusal storm is the one of the three that is a failure rather than a
  # request, so its row is failed and the failure is raised to the caller: a job
  # that was refused read after read earns its retry.
  defp finish_stopped(run, {:refused, _errors} = reason, _actor, trigger) do
    message = Stop.message(reason)
    fail_run(run, message, [], trigger)
    {:error, message}
  end

  defp finish_stopped(run, reason, actor, trigger) do
    stats = Repo.get(SyncRun, run.id).stats || %{}
    sentence = Stop.message(reason)

    {:ok, run} =
      run
      |> SyncRun.changeset(%{
        status: "cancelled",
        finished_at: now(),
        stats: stats,
        error: "#{sentence}; the #{stats["pages"] || 0} pages listed before that stay"
      })
      |> Repo.update()

    Log.add(:warn, "sync stopped: #{sentence}", sync_run_id: run.id)

    log_traffic_summary()
    Log.current_run(nil)

    Audit.log(actor, SyncRun.audit_event_cancelled(run, by: actor_name(actor), trigger: trigger))

    {:ok, run}
  end

  defp actor_name({:user, %{email: email}}), do: email
  defp actor_name({:system, name}), do: name
  defp actor_name(other), do: inspect(other)

  # Checked between pages, never inside one: a page is written in a transaction
  # of its own, so stopping between two of them leaves nothing half-done.
  # How many already-current pages a run names in its log before it settles for
  # the total. Naming them is what turns "1 listed, 1 unchanged" into an answer.
  @listed_by_name 20

  @cancel_check_every 10

  # How many refusals in a row end a run. One refused page is a restricted page;
  # a fifth of a space refused is the account or the session, and a run that
  # keeps asking turns one diagnosis into 1,472 identical lines.
  @refusals_before_stopping 10

  # How many listed pages a run looks up in the mirror at a time. A space can
  # hold hundreds of thousands of pages, and one query per listed page would be
  # one round trip each, so the chunks are large but far below either database's
  # limit on bind parameters (Postgres 65535, SQLite 32766).
  @pages_per_probe 500

  @doc false
  # A long phase with no pages of its own to count — the link repair, the
  # dynamic-page refresh — still has to stop when a person asked it to, and this
  # is the question it asks between pages.
  def stop_requested!(opts), do: check_cancelled!(opts)

  defp check_cancelled!(opts) do
    # A pause is checked here as well as at the start of a run: a run that is
    # already reading books hundreds of calls a minute, and "paused" that only
    # applies to the next run is not a pause.
    check_paused!()

    case opts[:run_id] do
      nil -> :ok
      run_id -> if cancel_requested?(run_id), do: Stop.now(:cancelled), else: :ok
    end
  end

  defp check_paused! do
    # A pause is not an error and does not unwind as one: the work stops, and
    # the process that owns the run says why (see `Stop`).
    if Settings.sync_paused?(), do: Stop.now({:paused, Settings.paused_sentence()})
    :ok
  end

  # Asked between every step — twice a page — and each ask is a round trip, which
  # is why skipping it for a run this node owns looked free (`Sync.Runs` stops
  # those by exiting the process). It is not free: the row is also how a stop
  # that arrives from anywhere else lands, and `stop_test.exs` and
  # `page_failure_test.exs` hold a run on this node to noticing one written
  # mid-page. The 88 statements a 40-page run spends on it are the price of a
  # cancel that works from any process.
  defp cancel_requested?(run_id) do
    Repo.exists?(from(r in SyncRun, where: r.id == ^run_id and not is_nil(r.cancel_requested_at)))
  end

  # The newest refusal is at the head, because errors are prepended. A throttle
  # stops the run at once — the site has said "not now", and every further page
  # spends the same answer — where a refusal has to be the whole of the newest
  # few: a run that hit ten locked pages while reading a thousand is not a run
  # that lost its credentials.
  defp stop_when_the_site_refuses!(errors) do
    case Enum.take(errors, @refusals_before_stopping) do
      newest ->
        case Enum.find_value(newest, &throttled_for/1) do
          nil ->
            if length(newest) == @refusals_before_stopping and Enum.all?(newest, &refusal?/1),
              do: Stop.now({:refused, newest})

          seconds ->
            Stop.now(
              {:paused, "the site is throttling the mirror (429) and asked for #{seconds}s"}
            )
        end
    end
  end

  # The number the site asked to be left alone for, wherever the answer nested
  # it: a page's restrictions, comments and files all read the same client.
  defp throttled_for(%{reason: reason}), do: throttle_in(reason)

  defp throttle_in({:throttled, seconds}) when is_integer(seconds), do: seconds
  defp throttle_in({_scope, reason}), do: throttle_in(reason)
  defp throttle_in(_other), do: nil

  defp refusal?(%{reason: {:forbidden, _detail}}), do: true
  defp refusal?(%{reason: {:unauthorized, _detail}}), do: true
  defp refusal?(%{reason: {_scope, reason}}), do: refusal?(%{reason: reason})
  defp refusal?(_other), do: false

  # The dashboard shows a run while it runs, so the counters have to move while
  # the run moves: the row is written as the pages are counted, not only at the
  # end. The phase is what the dashboard's live strip names.
  defp record_progress(opts, counts) do
    record_stats(opts, Map.put(page_counts(counts), "phase", "pages"))
  end

  # Which step the run is on now, for the same strip.
  defp record_phase(opts, phase), do: record_stats(opts, %{"phase" => phase})

  # Stats are merged, not replaced: the trigger written when the run started has
  # to survive every flush, or the strip loses the reason the run happened.
  defp record_stats(opts, changes) do
    with run_id when not is_nil(run_id) <- opts[:run_id],
         %SyncRun{} = run <- Repo.get(SyncRun, run_id) do
      Repo.update_all(from(r in SyncRun, where: r.id == ^run_id),
        set: [stats: Map.merge(run.stats || %{}, changes)]
      )

      announce(run_id)
    else
      _no_run -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # The queue
  # ---------------------------------------------------------------------------

  # Waiting for a free slot, for its schedule, or for its next attempt — the
  # states in which a job has not started. `executing` is deliberately absent:
  # once a job runs it is a run, and stopping it is `cancel/2`.
  @queued_states ~w(available scheduled retryable)

  @doc """
  The sync jobs waiting their turn, next first.

  The queue is a place an operator acts on — a webhook storm, a wrong press of
  "sync one space" — so the dashboard lists what waits there beside the runs
  that already happened, rather than only inside Oban's own tables.
  """
  @spec queued(pos_integer()) :: [Job.t()]
  def queued(limit \\ 10) do
    from(j in Job,
      where: j.queue == "sync" and j.state in ^@queued_states,
      order_by: [asc: j.scheduled_at, asc: j.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc """
  Drops a queued sync before anything picks it up.

  The state filter is part of the update, so a job that started between the
  page rendering and the click is left alone — the caller gets
  `{:error, :not_queued}` and stops offering the button. What was cancelled
  keeps its row, marked `cancelled`, and is audited, so the queue remembers
  that someone dropped the work.
  """
  @spec cancel_queued(integer(), Audit.actor()) :: {:ok, Job.t()} | {:error, :not_queued}
  def cancel_queued(job_id, actor) when is_integer(job_id) do
    with %Job{} = job <- Repo.get(Job, job_id),
         {:ok, 1} <-
           Oban.cancel_all_jobs(
             from(j in Job, where: j.id == ^job_id and j.state in ^@queued_states)
           ) do
      Log.add(:warn, "a queued sync was cancelled before it started", by: actor_name(actor))
      Audit.log(actor, audit_event_dequeued(job, actor))

      {:ok, Repo.get(Job, job_id)}
    else
      _gone_or_started -> {:error, :not_queued}
    end
  end

  defp audit_event_dequeued(job, actor) do
    Audit.Entry.new("sync.dequeued", "sync_job", job.id, %{
      worker: job.worker,
      args: job.args,
      by: actor_name(actor)
    })
  end

  # ---------------------------------------------------------------------------
  # Account status
  # ---------------------------------------------------------------------------

  # A page sync is one page; asking the site about every known account belongs
  # to the runs that see the site as a whole.
  defp reconcile_accounts(:page, _source, stats, errors, _opts), do: {stats, errors}

  defp reconcile_accounts(_mode, source, stats, errors, opts) do
    if identities?(opts) do
      record_phase(opts, "accounts")
      {checked, account_errors} = sync_account_statuses(source, opts)
      {Map.put(stats, "accounts", checked), errors ++ account_errors}
    else
      {stats, errors}
    end
  end

  # A run can be asked to leave the people alone: what changed upstream is the
  # content, and re-reading group membership and account statuses is the whole
  # cost of a run that has no reason to look at them. One flag, read wherever a
  # pass would ask the site about a person.
  defp identities?(opts), do: Keyword.get(opts, :identities, :sync) != :skip

  # Who might be switched off on the site while still holding a mirror account:
  # every Atlassian account id the mirror knows. A snapshot has to ask about a
  # lot of people, so the sweep is capped; the accounts that signed in here are
  # checked first, because those are the rows a flag actually changes.
  @max_account_checks 500

  defp sync_account_statuses(source, opts) do
    if function_exported?(source, :user_status, 2) do
      account_ids(opts)
      |> Enum.reduce({0, []}, fn id, acc -> check_account(source, id, acc, opts) end)
    else
      {0, []}
    end
  end

  defp account_ids(opts) do
    ids =
      (Accounts.account_ids() ++ Mirror.member_account_ids() ++ Mirror.account_ids())
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    case Keyword.get(opts, :people_limit, @max_account_checks) do
      :all -> ids
      limit -> Enum.take(ids, limit)
    end
  end

  defp check_account(source, account_id, {checked, errors}, opts) do
    case source.user_status(account_id, opts) do
      {:ok, status} ->
        Accounts.reconcile_site_status(
          account_id,
          Map.get(status, :email),
          site_state(Map.get(status, :account_status)),
          display_name: Map.get(status, :display_name)
        )

        {checked + 1, errors}

      # The site has no such account any more. That is not a failure and not a
      # switch-off: it is the one state a deployment may not relax.
      {:error, :not_found} ->
        Accounts.reconcile_site_status(account_id, nil, :deleted)
        {checked, errors}

      {:error, :not_supported} ->
        {checked, errors}

      {:error, reason} ->
        {checked, [error("account", account_id, reason) | errors]}
    end
  end

  # Atlassian reports `active`, `inactive` or `closed`, and nobody but `active`
  # can use the site. `closed` cannot be undone there, which is the mirror's
  # notion of deleted. Anything we do not recognise counts as switched off,
  # never as active: a site that says nothing is not evidence of anything.
  defp site_state("active"), do: :active
  defp site_state("inactive"), do: :disabled
  defp site_state("closed"), do: :deleted
  defp site_state(_unknown), do: :disabled

  # ---------------------------------------------------------------------------
  # Modes
  # ---------------------------------------------------------------------------

  # One page, read from the site: the parts a webhook's single page needs, in
  # the order that leaves the mirror readable at every step.
  defp sync_page(source, previous, confluence_id, opts) do
    with {:ok, dto} <- source.page(confluence_id, opts),
         {:ok, space, icon_errors} <- ensure_space(source, dto.space_key, opts),
         {:ok, entry} <- upsert_page_record(space, dto, previous, force: true) do
      resolve_trees([space])
      index = Mirror.page_index()
      record_phase(opts, "people")
      {members, group_errors, _refreshed} = sync_groups(source, opts)
      record_phase(opts, "details")
      {stats, errors} = sync_details(source, [entry], index, opts)
      {_spaces, permission_errors} = sync_space_permissions(source, [space])
      refresh_dynamic_pages(opts)
      # This page may be the target somebody's body was waiting for.
      relink_links([%{confluence_id: confluence_id}], opts)

      {Map.merge(stats, %{
         "spaces" => 1,
         "pages" => 1,
         "changed" => if(entry.change == :updated, do: 1, else: 0),
         "unchanged" => if(entry.change == :unchanged, do: 1, else: 0),
         "group_members" => members
       }), errors ++ icon_errors ++ permission_errors ++ group_errors}
      |> then(fn {stats, errors} -> {:ok, stats, errors} end)
    else
      {:error, reason} -> source_answer(:page, confluence_id, reason)
    end
  end

  # A run that read nothing is still a run that has to say so: the log line is
  # the answer to "why did the webhook do nothing?".
  defp left_live_doc_alone(previous, confluence_id) do
    age = DateTime.diff(now(), previous.synced_at)

    Log.add(
      :info,
      "left #{previous.title} alone: its copy is #{age}s old, and pages that move " <>
        "without their own version are read at most every " <>
        "#{Settings.live_doc_refresh_seconds()}s",
      confluence_id: confluence_id
    )

    {%{changed: 0, unchanged: 1}
     |> page_counts()
     |> Map.merge(%{"spaces" => 0, "group_members" => 0}), []}
  end

  # One clause per mode, and each mode's phases in its own function: a run is
  # five different jobs, and the dispatcher is the list of them.
  defp do_run(:snapshot, source, opts), do: run_snapshot(source, opts)
  defp do_run(:space, source, opts), do: run_space(source, opts)
  defp do_run(:people, source, opts), do: run_people(source, opts)
  defp do_run(:page, source, opts), do: run_page(source, opts)
  defp do_run(:incremental, source, opts), do: run_incremental(source, opts)

  defp run_snapshot(source, opts) do
    case source.spaces(opts) do
      {:ok, space_dtos} ->
        # Who may read what comes first: membership decides access, so it is
        # settled from the identities the mirror already has before content
        # moves. Anyone this run's pages introduce is added after the pages.
        record_phase(opts, "people")
        {people, people_errors, refreshed} = sync_groups(source, opts)
        record_phase(opts, "spaces")

        {space_dtos, skipped} = importable_spaces(space_dtos)
        {space_dtos, outside} = whitelisted_spaces(space_dtos)
        skipped = skipped + length(outside)

        # Asked before the filters, so "not listed" means the site did not name
        # it rather than "somebody narrowed CM_SPACES".
        {unlisted, unlisted_errors} = unlisted_spaces(space_dtos)

        {spaces, icon_errors} = upsert_spaces(source, space_dtos)
        {spaces_trashed, pages_trashed} = trash_outside_whitelist(outside)
        {spaces, permission_errors} = sync_space_permissions(source, spaces)

        {entries, counts, errors, absent} = sync_pages_of(spaces, source, opts)
        resolve_trees(spaces)
        index = Mirror.page_index()

        record_phase(opts, "people")
        {new_people, newcomer_errors, _} = sync_groups(source, opts, newcomers(refreshed))
        record_phase(opts, "details")
        {stats, detail_errors} = sync_details(source, entries, index, opts)
        record_phase(opts, "links")
        relink_links(entries, opts)

        # Restrictions and permissions are in by now, so the groups the content
        # depends on can finally be asked about.
        record_phase(opts, "groups")
        {group_rows, group_errors} = refresh_groups(source, opts)

        # Last, because it is about people rather than content: the bylines are
        # all in, so the faces can be asked for without asking twice.
        record_phase(opts, "people")
        {faces, face_errors} = sync_people(source, opts)

        stats =
          Map.merge(stats, %{
            "spaces" => length(spaces),
            "skipped_spaces" => skipped,
            "absent" => absent,
            "spaces_unlisted" => unlisted,
            "spaces_trashed" => spaces_trashed,
            "pages_trashed" => pages_trashed,
            "people" => faces,
            "group_members" => people + new_people + group_rows
          })
          |> Map.merge(page_counts(counts))

        {stats,
         errors ++
           unlisted_errors ++
           icon_errors ++
           permission_errors ++
           people_errors ++ newcomer_errors ++ detail_errors ++ group_errors ++ face_errors}
        |> then(fn {stats, errors} -> {:ok, stats, errors} end)

      {:error, reason} ->
        source_answer(:spaces, nil, reason)
    end
  end

  defp run_space(source, opts) do
    space_key = Keyword.fetch!(opts, :space_key)

    case ensure_space(source, space_key, opts) do
      {:ok, space, icon_errors} ->
        record_phase(opts, "people")
        {people, people_errors, refreshed} = sync_groups(source, opts)
        record_phase(opts, "spaces")
        {_spaces, permission_errors} = sync_space_permissions(source, [space])
        {entries, counts, errors, absent} = sync_pages_of([space], source, opts)
        resolve_trees([space])
        index = Mirror.page_index()

        record_phase(opts, "people")
        {new_people, newcomer_errors, _} = sync_groups(source, opts, newcomers(refreshed))
        record_phase(opts, "details")
        {stats, detail_errors} = sync_details(source, entries, index, opts)
        record_phase(opts, "links")
        relink_links(entries, opts)
        record_phase(opts, "people")
        {faces, face_errors} = sync_people(source, opts)
        members = people + new_people

        stats =
          Map.merge(stats, %{
            "spaces" => 1,
            "absent" => absent,
            "people" => faces,
            "group_members" => members
          })
          |> Map.merge(page_counts(counts))

        {stats,
         errors ++
           icon_errors ++
           permission_errors ++
           people_errors ++ newcomer_errors ++ detail_errors ++ face_errors}
        |> then(fn {stats, errors} -> {:ok, stats, errors} end)

      # A space the site will not answer for: the failure or the stop it is.
      {:error, reason} ->
        source_answer(:space, space_key, reason)
    end
  end

  # The people half of a run, on request: every identity the mirror knows is
  # asked which groups it is in, and every group the site lists is read for its
  # members — the direction that reaches people who never authored anything.
  # No page is listed and no page body is read.
  defp run_people(source, opts) do
    # The operator asked exactly this question, so the per-run cap that keeps a
    # snapshot bounded does not apply — and neither does a request to leave the
    # people alone, which is the opposite of what this run is.
    opts = opts |> Keyword.put(:people_limit, :all) |> Keyword.delete(:identities)

    record_phase(opts, "people")
    {members, people_errors, _refreshed} = sync_groups(source, opts)

    record_phase(opts, "groups")
    {group_rows, group_errors} = refresh_groups(source, opts)
    {faces, face_errors} = sync_people(source, opts)

    stats =
      %{changed: 0, unchanged: 0}
      |> page_counts()
      |> Map.put("group_members", members + group_rows)
      |> Map.put("people", faces)

    {stats, people_errors ++ group_errors ++ face_errors}
    |> then(fn {stats, errors} -> {:ok, stats, errors} end)
  end

  defp run_page(source, opts) do
    confluence_id = Keyword.fetch!(opts, :confluence_id)
    previous = Page |> Repo.get_by(confluence_id: confluence_id) |> light()

    # The webhook is right that a live doc changed; it says so every few
    # seconds. Reading it again would spend a body fetch, a render and a detail
    # pass on a copy nobody in the room needs, so a young live doc is answered
    # from what the mirror holds. An administrator's resync passes `force: true`
    # because "now" is exactly what pressing it means.
    if live_doc_fresh?(previous) and not Keyword.get(opts, :force, false) do
      {stats, errors} = left_live_doc_alone(previous, confluence_id)
      {:ok, stats, errors}
    else
      sync_page(source, previous, confluence_id, opts)
    end
  end

  defp run_incremental(source, opts) do
    since = Keyword.get(opts, :since, default_since())

    case source.changed_since(since, anonymous_body(opts, nil)) do
      {:ok, dtos} ->
        {extra, touched, touched_errors} = touched_pages(source, dtos, since, opts)

        # A page in a personal space is not imported through the side door. A
        # source that cannot answer ends the run here, as a term.
        with {:ok, dtos, skipped_personal} <-
               drop_personal_pages(source, dtos ++ extra, opts) do
          record_phase(opts, "people")
          {people, people_errors, refreshed} = sync_groups(source, opts)
          record_phase(opts, "spaces")
          {spaces, icon_errors} = ensure_spaces_for(source, dtos, opts)

          # A space the site names and this mirror has never listed is read here,
          # whatever mode the run is: `changed_since` only reports pages that
          # moved inside its window, so such a space would otherwise wait for a
          # snapshot nobody knew to run.
          {discovered, discovered_counts, discovered_errors, absent, skipped_spaces} =
            discover_spaces(source, opts)

          spaces = Enum.uniq_by(spaces ++ discovered, & &1.id)
          {spaces, permission_errors} = sync_space_permissions(source, spaces)

          {entries, changed_counts, errors} =
            upsert_entries(dtos, spaces, Keyword.put(opts, :force, touched))

          counts = add_counts(changed_counts, discovered_counts)

          resolve_trees(spaces)
          log_listing(dtos, entries)
          index = Mirror.page_index()

          record_phase(opts, "people")
          {new_people, newcomer_errors, _} = sync_groups(source, opts, newcomers(refreshed))
          record_phase(opts, "details")
          {stats, detail_errors} = sync_details(source, entries, index, opts)
          record_phase(opts, "backlog")
          {caught_up, catch_up_errors} = catch_up_details(source, opts)
          record_phase(opts, "links")
          relink_links(entries, opts)
          record_phase(opts, "people")
          {faces, face_errors} = sync_people(source, opts)

          stats =
            stats
            |> Map.merge(caught_up)
            |> Map.merge(%{
              "spaces" => length(spaces),
              "spaces_discovered" => length(discovered),
              "absent" => absent,
              "skipped_spaces" => skipped_spaces,
              "skipped_personal" => skipped_personal,
              "details_relisted" => length(extra),
              "people" => faces,
              "group_members" => people + new_people
            })
            |> Map.merge(page_counts(counts))

          {stats,
           errors ++
             touched_errors ++
             icon_errors ++
             discovered_errors ++
             permission_errors ++
             people_errors ++
             newcomer_errors ++
             detail_errors ++
             catch_up_errors ++
             face_errors}
          |> then(fn {stats, errors} -> {:ok, stats, errors} end)
        end

      {:error, :not_supported} ->
        do_run(:snapshot, source, opts)

      {:error, reason} ->
        source_answer(:changed_since, since, reason)
    end
  end

  # Comments and attachments have versions of their own and never bump their
  # page's, so the page window cannot see them: a reply arrives, a screenshot is
  # pasted in, and the page stays at version 1 while an incremental run reports
  # nothing to do. The pages whose children moved are read and handed to the
  # detail pass as forced work.
  defp touched_pages(source, dtos, since, opts) do
    if function_exported?(source, :touched_since, 2) do
      case source.touched_since(since, opts) do
        {:ok, touched} ->
          known = MapSet.new(dtos, & &1.id)

          {extra, errors} =
            fetch_pages(source, Enum.reject(touched.pages, &MapSet.member?(known, &1)), opts)

          if touched.space_attachments > 0 do
            Log.add(
              :info,
              "#{touched.space_attachments} file(s) changed that belong to a space, not a page",
              kind: :sync
            )
          end

          {extra, MapSet.new(touched.pages), errors}

        {:error, reason} ->
          # The run still does what it can: the pages are mirrored either way,
          # and the failure is reported as an error on the run rather than
          # swallowed into a clean-looking sync.
          Log.add(
            :warn,
            "could not ask what comments and attachments changed: #{inspect(reason)}"
          )

          {[], MapSet.new(), [error("comments", since, reason)]}
      end
    else
      {[], MapSet.new(), []}
    end
  end

  # Pages a changed comment or file pointed at: read so the detail pass can run
  # against them. A page deleted between the two queries is not an error here —
  # the page listing owns deletion.
  # A comment or a file moved under these pages, so each one is read in full.
  # They are read the way the detail pass reads: a handful at once, paced by the
  # source's own rate limiter — one at a time made a busy comment window a queue
  # of round trips with the site's latency multiplied into it.
  defp fetch_pages(source, ids, opts) do
    ids
    |> Task.async_stream(fn id -> read_page(source, id, opts) end,
      max_concurrency: concurrency(),
      timeout: :infinity,
      ordered: true
    )
    |> Enum.reduce({[], []}, fn
      {:ok, {_id, {:ok, dto}}}, {dtos, errors} ->
        {[dto | dtos], errors}

      {:ok, {_id, {:error, :not_found}}}, acc ->
        acc

      {:ok, {id, {:error, reason}}}, {dtos, errors} ->
        {dtos, [error("page", id, reason) | errors]}
    end)
    |> then(fn {dtos, errors} -> {Enum.reverse(dtos), errors} end)
  end

  # A read that dies is this one page's trouble: `async_stream` links its tasks
  # to the caller, so an exception inside one would take the whole run down
  # instead of being the line the operator reads.
  defp read_page(source, id, opts) do
    {id, source.page(id, opts)}
  rescue
    error -> {id, {:error, error}}
  end

  # A run that says "1 listed, 1 unchanged" and stops leaves the reader asking
  # which page and why nothing happened. While the listing is small the pages are
  # named, with the version the site reported; a snapshot says only the totals.
  defp log_listing(dtos, entries) do
    visited = MapSet.new(entries, & &1.dto.id)
    current = Enum.reject(dtos, &MapSet.member?(visited, &1.id))

    case length(current) do
      count when count in 1..@listed_by_name ->
        Enum.each(current, fn dto ->
          Log.add(:info, "already current: #{dto.title}",
            page: dto.id,
            space: dto.space_key,
            version: dto.version.number,
            modified: DateTime.to_iso8601(dto.updated_at)
          )
        end)

      count when count > @listed_by_name ->
        Log.add(:debug, "#{count} pages were already current; not named one by one",
          unchanged: count
        )

      _none ->
        :ok
    end
  end

  # A page whose details were never read — a mirror upgraded to this rule, or a
  # run that died between the page and its comments — has nothing pointing back
  # at it: its own version will not move again. Rather than walking every page
  # in the mirror, the index is asked which pages have comments or files at all,
  # and the ones whose details are missing are read; a source that cannot answer
  # is walked in id order instead. Either way the work per run is bounded and
  # what happened is reported.
  defp catch_up_details(source, opts) do
    if Mirror.pages_awaiting_details(1) == [] do
      # The common case: one query and no requests to Confluence.
      {%{}, []}
    else
      {ids, errors} = backlog_of(source, detail_backlog(), opts)
      detail_backlog_pages(source, ids, errors, opts)
    end
  end

  # The question is asked inside a window, never over the whole site: with no
  # bound it returns every comment and every file version the site has ever
  # held — a million attachments on a large site — and resolving them costs one
  # call per comment that names another comment. The point of asking is to
  # *prefer* the pages that moved lately when choosing what to catch up, not to
  # enumerate the corpus; a page outside the window waits for its own turn in
  # the mirror's backlog, which is what the fallback reads anyway.
  defp backlog_of(source, limit, opts) do
    since = Keyword.get(opts, :since) || default_since()

    if function_exported?(source, :touched_since, 2) do
      case source.touched_since(since, opts) do
        {:ok, touched} ->
          case Mirror.pages_awaiting_details_among(touched.pages, limit) do
            [] -> {Mirror.pages_awaiting_details(limit), []}
            ids -> {ids, []}
          end

        {:error, reason} ->
          # Reported, not swallowed: the id walk still runs, and the operator
          # sees that the cheap question was not answered.
          Log.add(:warn, "could not ask which pages have comments or files: #{inspect(reason)}")
          {Mirror.pages_awaiting_details(limit), [error("comments", :backlog, reason)]}
      end
    else
      {Mirror.pages_awaiting_details(limit), []}
    end
  end

  defp detail_backlog_pages(_source, [], errors, _opts), do: {%{}, errors}

  defp detail_backlog_pages(source, ids, errors, opts) do
    {dtos, fetch_errors} = fetch_pages(source, ids, opts)
    {spaces, icon_errors} = ensure_spaces_for(source, dtos, opts)

    {entries, _counts, upsert_errors} =
      upsert_entries(dtos, spaces, Keyword.put(opts, :force, MapSet.new(ids)))

    resolve_trees(spaces)
    {stats, detail_errors} = sync_details(source, entries, Mirror.page_index(), opts)

    Log.add(:info, "caught up on #{length(entries)} page(s) whose details had never been read",
      pages: length(entries)
    )

    {Map.put(stats, "details_caught_up", length(entries)),
     errors ++ fetch_errors ++ icon_errors ++ upsert_errors ++ detail_errors}
  end

  defp detail_backlog, do: Settings.sync_detail_backlog()

  # A source that refused answers with what it means for the run, as a term:
  # a failure the row records, or a stop it ends with. Nothing here raises.
  defp source_answer(_scope, _id, {:paused, sentence}),
    do: {:stopped, {:paused, sentence}}

  defp source_answer(scope, id, reason) do
    # A site that throttled the client past every retry did not break the run:
    # it told it to come back. The run stops, keeping what it wrote.
    case throttle_in(reason) do
      nil ->
        message =
          "Confluence #{scope} fetch failed#{if id, do: " for #{inspect(id)}"}: #{inspect(reason)}"

        {:error, message}

      seconds ->
        {:stopped, {:paused, "the site is throttling the mirror (429) and asked for #{seconds}s"}}
    end
  end

  # A snapshot is the only run that sees the whole site, so it is the only run
  # that can notice a space is no longer listed. It does not act on that: a space
  # that disappears from the site's own listing is as likely to be a token that
  # lost access as a space somebody deleted, and the two cannot be told apart
  # from the answer. The run says which spaces it did not find and leaves every
  # row where it is, for an operator — and an empty listing says nothing at all,
  # which is the same guard the per-space page listing gets.
  defp unlisted_spaces([]), do: {0, []}

  defp unlisted_spaces(space_dtos) do
    unlisted = Mirror.spaces_not_listed(Enum.map(space_dtos, & &1.key))

    {length(unlisted), Enum.map(unlisted, &error("space", &1.key, :not_listed_by_the_source))}
  end

  # Everyone has a personal space, and mirroring the sync account's own drafts
  # is rarely what an operator wants, so personal spaces are skipped unless the
  # deployment asks for them (`CM_SYNC_PERSONAL_SPACES=true`). The filter is not
  # only for a whole-site snapshot: an incremental run that finds a new page in
  # somebody's private space must skip it too, or the space arrives through the
  # back door. Syncing one space explicitly still works — that is a request, not
  # a discovery.
  defp importable_spaces(space_dtos) do
    if personal_spaces?() do
      {space_dtos, 0}
    else
      personal = Enum.filter(space_dtos, &(&1[:type] == "personal"))
      {space_dtos -- personal, length(personal)}
    end
  end

  # The same rule for a space the mirror already holds: a personal space that was
  # skipped when the site was listed is not read now because it exists here.
  defp importable_space?(%Space{type: "personal"}), do: personal_spaces?()
  defp importable_space?(%Space{}), do: true

  # A space nobody asked for is not imported, and one that leaves the whitelist
  # is trashed — softly: its rows stay, and naming it again brings it back on the
  # next run. This is the one removal the sync still performs, because it is an
  # operator's decision about configuration rather than an answer from the site
  # (see `unlisted_spaces/1` for the case that only reports).
  defp whitelisted_spaces(space_dtos) do
    case SpaceScope.wanted() do
      :all ->
        {space_dtos, []}

      keys ->
        Enum.split_with(space_dtos, &SpaceScope.import?(keys, &1.key))
    end
  end

  defp trash_outside_whitelist([]), do: {0, 0}

  defp trash_outside_whitelist(dtos) do
    trashed =
      Enum.flat_map(dtos, fn dto ->
        case Mirror.get_space_by_key(dto.key) do
          nil -> []
          space -> [{space, Mirror.trash_space(space)}]
        end
      end)

    Enum.each(trashed, fn {space, pages} ->
      Audit.log(Audit.system_actor(), Space.audit_event_space_deleted(space, pages))
    end)

    {length(trashed), trashed |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
  end

  # `changed_since` only names pages that moved inside the window, so a space the
  # site created outside it — or one whose row was made by a single changed page,
  # whose listing was never read — would wait for a snapshot nobody knew to run.
  # Every run therefore reads the site's space list once and finishes what it
  # finds: a row for a space the mirror has never seen, and a full page listing
  # for every space whose listing has never been read.
  #
  # The pages come in with their bodies (a listing carries `body.storage`), so
  # the space is readable as soon as this returns; comments, attachments and
  # restrictions are the detail backlog's business, at its own bounded rate.
  defp discover_spaces(source, opts) do
    case source.spaces(opts) do
      {:ok, dtos} ->
        {dtos, personal} = importable_spaces(dtos)
        {dtos, outside} = whitelisted_spaces(dtos)
        outside = length(outside)
        listed = Mirror.space_listing_state()

        {unknown, known} = Enum.split_with(dtos, &(not Map.has_key?(listed, &1.key)))
        {new_spaces, icon_errors} = upsert_spaces(source, unknown)

        # A space the mirror already holds names an address too, and a
        # workspace re-pointed at another address of the same wiki would keep
        # the old one for ever: a row is written once, when the space is first
        # seen. One column, only when it differs (`Mirror.refresh_space_address/2`).
        Enum.each(known, fn dto ->
          case Mirror.get_space_by_key(dto.key) do
            nil -> :ok
            space -> Mirror.refresh_space_address(space, dto[:url])
          end
        end)

        unlisted =
          known
          |> Enum.map(&listed[&1.key])
          |> Enum.reject(& &1.pages_listed_at)
          |> Enum.filter(&(importable_space?(&1) and SpaceScope.import?(&1.key)))

        spaces = new_spaces ++ unlisted

        if spaces != [] do
          Log.add(
            :info,
            "the site names #{length(spaces)} space(s) this mirror has never listed; reading them now",
            spaces: length(spaces)
          )
        end

        {_entries, counts, listing_errors, absent} = sync_pages_of(spaces, source, opts)

        # `_entries` is deliberate: their pages are readable from the listing
        # body, and rendering them here would make one run cost a snapshot.
        {spaces, counts, icon_errors ++ listing_errors, absent, personal + outside}

      {:error, reason} ->
        # Reported, not swallowed: a mirror that cannot list the site cannot
        # know what it is missing, and the operator should see that in the run.
        {[], %{changed: 0, unchanged: 0}, [error("spaces", nil, reason)], 0, 0}
    end
  end

  # An incremental run only has page DTOs, and a page does not say what kind of
  # space it lives in, so the space list answers for it. A failure to read the
  # list fails the run: silently importing a personal space is worse than a
  # retry.
  defp drop_personal_pages(source, dtos, opts) do
    if personal_spaces?() do
      {:ok, dtos, 0}
    else
      case source.spaces(opts) do
        {:ok, space_dtos} ->
          personal =
            space_dtos
            |> Enum.filter(&(&1[:type] == "personal"))
            |> MapSet.new(& &1.key)

          kept = Enum.reject(dtos, &MapSet.member?(personal, &1.space_key))
          {:ok, kept, length(dtos) - length(kept)}

        {:error, reason} ->
          source_answer(:spaces, nil, reason)
      end
    end
  end

  @doc """
  Whether this mirror takes personal (`~account`) spaces.

  Off by default: everyone has one, it holds their drafts, and mirroring it is a
  decision rather than an accident — `CM_SYNC_PERSONAL_SPACES=true` is that
  decision. Read here rather than from a copy, because more than the sync asks:
  a picker must not *offer* what a discovery would skip, and the desktop tool
  builds its bulk run out of a listing (a copy of this rule in another module is
  how it came to import personal spaces while a deployment would have skipped
  them).
  """
  @spec personal_spaces?() :: boolean()
  def personal_spaces? do
    :confluence_phx_mirror
    |> Application.get_env(:sync, [])
    |> Keyword.get(:personal_spaces, false)
  end

  # ---------------------------------------------------------------------------
  # Spaces and pages
  # ---------------------------------------------------------------------------

  defp upsert_spaces(source, space_dtos) do
    Enum.map_reduce(space_dtos, [], fn dto, errors ->
      {space, icon_errors} = upsert_space(source, dto)
      {space, errors ++ icon_errors}
    end)
  end

  defp upsert_space(source, dto) do
    previous_icon = previous_icon_path(dto.key)
    {:ok, space} = Mirror.upsert_space(space_attrs(dto))

    case mirror_space_icon(source, space, previous_icon) do
      {:ok, space} -> {space, []}
      {:error, reason} -> {space, [error("space", space.key, {:icon, reason})]}
    end
  end

  defp previous_icon_path(key) do
    case Mirror.get_space_by_key(key) do
      nil -> nil
      space -> space.icon_path
    end
  end

  defp space_attrs(dto) do
    %{
      key: dto.key,
      # What the site calls it, when that differs in case from the mirror's
      # upper-cased identity — see `Mirror.Space.source_key/1`.
      source_key: dto[:key],
      name: dto.name,
      type: dto[:type] || "global",
      description: dto[:description],
      homepage_confluence_id: dto[:homepage_id],
      external_url: dto[:url],
      labels: dto[:labels] || [],
      icon_path: get_in(dto, [:icon, :path]),
      synced_at: now()
    }
  end

  # The icon is content like an attachment: the bytes live in the blob store and
  # the row says where. Confluence versions the upstream path, so an unchanged
  # path whose blob is on disk means there is nothing to fetch. An icon that went
  # away upstream takes its bytes with it.
  defp mirror_space_icon(source, space, previous_path) do
    cond do
      is_nil(space.icon_path) -> forget_space_icon(space)
      not function_exported?(source, :space_icon, 2) -> {:ok, space}
      space.icon_path == previous_path and blob_present?(space.icon_blob_key) -> {:ok, space}
      true -> fetch_space_icon(source, space)
    end
  end

  defp forget_space_icon(%Space{icon_blob_key: nil} = space), do: {:ok, space}

  defp forget_space_icon(space) do
    Store.delete(space.icon_blob_key)

    case update_space_icon(space, %{icon_blob_key: nil, icon_media_type: nil, icon_sha256: nil}) do
      {:ok, space} ->
        Log.add(:debug, "space icon gone upstream: #{space.key}", space: space.key)
        {:ok, space}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp fetch_space_icon(source, space) do
    with {:ok, %{body: bytes, media_type: media_type}} <-
           source.space_icon(%{path: space.icon_path}, []),
         key = Key.space_icon(space.key, media_type),
         {:ok, _key} <- Store.put(key, bytes) do
      # A changed media type changes the extension, and with it the key.
      if space.icon_blob_key && space.icon_blob_key != key, do: Store.delete(space.icon_blob_key)

      attrs = %{
        icon_blob_key: key,
        icon_media_type: media_type,
        icon_sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      }

      case update_space_icon(space, attrs) do
        {:ok, space} ->
          Log.add(:debug, "space icon mirrored: #{space.key}", space: space.key)
          {:ok, space}

        {:error, changeset} ->
          {:error, changeset}
      end
    end
  end

  defp update_space_icon(space, attrs), do: space |> Space.changeset(attrs) |> Repo.update()

  defp blob_present?(nil), do: false
  defp blob_present?(key), do: Store.exists?(key)

  # The run is asked for the mirror's own key (`DS`), and the site lists its own
  # spelling (`ds` on a Data Center install, whose routes are case-sensitive).
  # Comparing the two as strings found nothing, so a resync of such a space made
  # a placeholder named after the key it was asked for — overwriting the space's
  # name, icon and labels — and then asked the site for a key it does not have.
  defp ensure_space(source, space_key, opts) do
    requested = Space.normalise_key(space_key)

    case source.spaces(opts) do
      {:ok, space_dtos} ->
        case Enum.find(space_dtos, &(Space.normalise_key(&1.key) == requested)) do
          nil ->
            with {:ok, space} <-
                   Mirror.upsert_space(%{
                     key: requested,
                     source_key: space_key,
                     name: space_key,
                     type: "global"
                   }),
                 do: {:ok, space, []}

          dto ->
            {space, icon_errors} = upsert_space(source, dto)
            {:ok, space, icon_errors}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Who may read a space is mirrored when the source can read it. Cloud answers
  # it on the space itself (`?expand=permissions`); a source that cannot is not
  # an error: the space is simply open, exactly as it is for the sync account.
  defp sync_space_permissions(source, spaces) do
    Enum.map_reduce(spaces, [], fn space, errors ->
      case fetch_space_permissions(source, space) do
        {:ok, permissions} ->
          {:ok, _} = Mirror.replace_space_permissions(space, permissions)
          {space, errors}

        :unsupported ->
          {space, errors}

        {:error, reason} ->
          {space, [error("space", space.key, {:space_permissions, reason}) | errors]}
      end
    end)
  end

  defp fetch_space_permissions(source, space) do
    if function_exported?(source, :space_permissions, 2) do
      case source.space_permissions(Space.source_key(space), []) do
        {:error, :not_supported} -> :unsupported
        other -> other
      end
    else
      :unsupported
    end
  end

  # Groups are how Confluence grants access, so a run settles them **first**:
  # the identities the mirror already knows are refreshed before any content
  # moves. Confluence never lists its users, so `:everyone` here means exactly
  # that — the people the last run's content named. Anyone this run's content
  # introduces is refreshed by a second, smaller pass (`newcomers/1`), which is
  # the closest a Cloud mirror can come to "users first, then spaces".
  #
  # The other direction — "who is in this group" — is `refresh_groups/2`, and it
  # belongs to the runs that meet the site whole: see its comment. A run about
  # some content settles membership the way this pass does, one person at a time.
  #
  # Returns how many membership rows were written and which account ids were
  # asked about, so the second pass knows who is left.
  defp sync_groups(source, opts, only \\ :everyone) do
    if identities?(opts) do
      {refreshed, stored, errors} = refresh_memberships(source, opts, only)
      {stored, errors, refreshed}
    else
      {0, [], []}
    end
  end

  # A face is one request per person, so the sweep is capped and ordered like the
  # membership one. A source that cannot read people is skipped whole: the
  # mirror keeps the initials it already draws.
  @max_person_checks 200

  defp sync_people(source, opts) do
    if identities?(opts) and function_exported?(source, :person, 2) do
      limit = Keyword.get(opts, :people_limit, @max_person_checks)

      Mirror.people_to_visit(limit: limit)
      |> Enum.reduce({0, []}, fn identity, {stored, errors} ->
        case mirror_person(source, identity, opts) do
          {:ok, :stored} -> {stored + 1, errors}
          {:error, reason} -> {stored, [error("person", identity.account_id, reason) | errors]}
        end
      end)
    else
      {0, []}
    end
  end

  defp mirror_person(source, identity, opts) do
    with {:ok, person} <- source.person(identity.account_id, opts),
         {:ok, picture} <- store_person_picture(identity.account_id, person[:avatar]),
         {:ok, _row} <-
           Mirror.upsert_person(
             Map.merge(picture, %{
               account_id: identity.account_id,
               display_name: person[:display_name] || identity.display_name,
               synced_at: now()
             })
           ) do
      {:ok, :stored}
    end
  end

  defp store_person_picture(_account_id, nil), do: {:ok, %{}}

  defp store_person_picture(account_id, %{body: bytes, media_type: media_type}) do
    key = Key.person_avatar(account_id, media_type)

    with {:ok, _key} <- Store.put(key, bytes) do
      {:ok,
       %{
         avatar_blob_key: key,
         avatar_media_type: media_type,
         avatar_sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
       }}
    end
  end

  # A snapshot meets a lot of people, and every one of them is a request, so the
  # sweep is capped; the order is stable, so the same people are refreshed.
  # `:people_limit` lifts the cap for a run that was asked about everyone.
  @max_membership_checks 200

  defp refresh_memberships(source, opts, only) do
    limit = Keyword.get(opts, :people_limit, @max_membership_checks)

    if function_exported?(source, :groups_of_account, 2) do
      only
      |> identities_to_refresh(limit)
      |> Enum.reduce({[], 0, []}, fn identity, {refreshed, stored, errors} ->
        {saved, new_errors} = refresh_membership(source, identity, opts)
        {[identity.account_id | refreshed], stored + saved, errors ++ new_errors}
      end)
    else
      # A source that only answers "who is in this group" has nothing to say
      # here; `refresh_groups/2` is its half of the work.
      {[], 0, []}
    end
  end

  defp identities_to_refresh(:everyone, limit), do: capped(Mirror.known_identities(), limit)

  defp identities_to_refresh(%MapSet{} = only, limit) do
    Mirror.known_identities()
    |> Enum.filter(&MapSet.member?(only, &1.account_id))
    |> capped(limit)
  end

  defp capped(identities, :all), do: identities
  defp capped(identities, limit), do: Enum.take(identities, limit)

  defp refresh_membership(source, identity, opts) do
    case source.groups_of_account(identity.account_id, opts) do
      {:ok, groups} ->
        {:ok, stored} = Mirror.replace_subject_groups(identity, groups)
        {stored, []}

      {:error, :not_supported} ->
        {0, []}

      # The account is gone from the site; so is its membership.
      {:error, :not_found} ->
        {:ok, _} = Mirror.replace_subject_groups(identity, [])
        {0, []}

      {:error, reason} ->
        {0, [error("account", identity.account_id, reason)]}
    end
  end

  # The people the content named that the first sweep did not cover.
  defp newcomers(refreshed) do
    known =
      Mirror.known_identities()
      |> Enum.map(& &1.account_id)
      |> MapSet.new()

    MapSet.difference(known, MapSet.new(refreshed))
  end

  # Rosters belong to the runs that meet the site whole. A group can be the whole
  # staff, and its members cost one request per fifty people: a sync of one space
  # would spend thousands of calls on people the space never mentions, and look
  # hung rather than busy. What a run about content needs is the membership of the
  # people its content names, and that is `sync_groups/3`, which asks per person.
  # `:snapshot` and `:people` read the rosters; `:people` is the button for "now".
  defp refresh_groups(source, opts) do
    cond do
      not identities?(opts) ->
        {0, []}

      # A group whose members the site pages through is read a page at a time:
      # a group can be the whole staff, and holding it in memory is what breaks
      # a site with hundreds of thousands of people.
      function_exported?(source, :each_group_member_page, 3) ->
        stream_groups(source, opts)

      function_exported?(source, :group_members, 2) ->
        list_groups(source, opts)

      true ->
        {0, []}
    end
  end

  # Every group the site lists, not only the ones the content refers to: a
  # group's membership is how a mirror learns about people who never authored
  # anything and never signed in.
  defp stream_groups(source, opts) do
    case source.groups(opts) do
      {:ok, groups} ->
        groups
        |> Enum.uniq_by(&Mirror.GroupMember.key(&1.name))
        |> Enum.reduce({0, []}, &stream_group(source, &1, &2, opts))

      {:error, reason} ->
        {0, [error("groups", nil, reason)]}
    end
  end

  defp stream_group(source, group, {count, errors}, opts) do
    # The marker every page of this read carries, so the prune at the end drops
    # exactly the people the site no longer lists. Unique per read rather than a
    # timestamp: two runs inside one second still have to tell their rows apart.
    seen_in = System.unique_integer([:positive])
    sink = &Mirror.put_group_members(group.name, &1, seen_in)

    case source.each_group_member_page(group, opts, sink) do
      {:ok, stored} ->
        Mirror.forget_group_members_not_seen_in(group.name, seen_in)
        {count + stored, errors}

      {:error, :not_found} ->
        {:ok, _} = Mirror.replace_group_members(group.name, [])
        {count, errors}

      {:error, :not_supported} ->
        {count, errors}

      {:error, reason} ->
        {count, [error("group", group.name, reason) | errors]}
    end
  end

  defp list_groups(source, opts) do
    groups_to_refresh()
    |> Enum.reduce({0, []}, &refresh_group(source, &1, &2, opts))
  end

  defp groups_to_refresh do
    config_groups = for key <- Admins.admin_groups(), do: {key, key}
    Enum.uniq_by(Mirror.referenced_groups() ++ config_groups, &elem(&1, 1))
  end

  defp refresh_group(source, {name, _key}, {count, errors}, opts) do
    case source.group_members(name, opts) do
      {:ok, members} ->
        {:ok, stored} = Mirror.replace_group_members(name, members)
        {count + stored, errors}

      # The site simply has no such group; that is an empty membership, not a
      # failure a reader should see.
      {:error, :not_found} ->
        {:ok, _} = Mirror.replace_group_members(name, [])
        {count, errors}

      {:error, :not_supported} ->
        {count, errors}

      {:error, reason} ->
        {count, [error("group", name, reason) | errors]}
    end
  end

  defp ensure_spaces_for(source, dtos, opts) do
    keys = dtos |> Enum.map(& &1.space_key) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    {spaces, errors} =
      Enum.reduce(keys, {[], []}, fn key, {spaces, errors} ->
        case ensure_space(source, key, opts) do
          {:ok, space, icon_errors} -> {[space | spaces], errors ++ icon_errors}
          {:error, _} -> {spaces, errors}
        end
      end)

    {Enum.reverse(spaces), errors}
  end

  defp sync_pages_of(spaces, source, opts) do
    {entries, counts, errors, absent} =
      Enum.reduce(spaces, {[], %{changed: 0, unchanged: 0}, [], 0}, fn space,
                                                                       {entries, counts, errors,
                                                                        absent} ->
        check_cancelled!(opts)

        case source.pages(Space.source_key(space), anonymous_body(opts, space.key)) do
          {:ok, dtos} ->
            {upserted, space_counts, page_errors} = upsert_entries(dtos, [space], opts)
            {flagged, guard_errors} = reconcile_deletions(space, dtos)

            # The space is only marked as listed once the whole listing landed:
            # a run stopped halfway leaves it unlisted, and the next run reads it
            # again rather than believing half of it.
            Mirror.mark_space_listed(space)

            counts = add_counts(counts, space_counts)
            record_progress(opts, counts)

            # `Enum.reverse(list, acc)` prepends a whole space at once: `entries
            # ++ upserted` copies every entry of every space before it, which is
            # quadratic in the size of the site (50k pages: 5.8 s of pure copy).
            {Enum.reverse(upserted, entries), counts, errors ++ page_errors ++ guard_errors,
             absent + flagged}

          {:error, reason} ->
            errors = [error("space", space.key, reason) | errors]
            stop_when_the_site_refuses!(errors)
            {entries, counts, errors, absent}
        end
      end)

    {Enum.reverse(entries), counts, errors, absent}
  end

  defp add_counts(left, right) do
    Map.merge(left, right, fn _key, a, b -> a + b end)
  end

  # `pages` is what the run saw; `changed` is what it had to look at. The gap is
  # the point of an incremental mirror, so it is reported, not hidden.
  defp page_counts(counts) do
    %{
      "pages" => counts.changed + counts.unchanged,
      "changed" => counts.changed,
      "unchanged" => counts.unchanged
    }
  end

  # A source that suddenly lists no pages for a space is far more likely to be
  # a permission or filtering problem than a mass deletion. Confluence export
  # tools guard against exactly this, so an empty listing never wipes a space.
  defp reconcile_deletions(space, [] = _dtos) do
    if Mirror.count_pages(space.id) > 0 do
      {0, [error("space", space.key, :empty_listing_kept_existing_pages)]}
    else
      {0, []}
    end
  end

  # A listing is evidence, not a verdict. It can leave a page out because the
  # page is gone — and just as easily because the token lost access to it, since
  # a page restriction added for the sync account looks exactly like a deletion
  # from here. So the sync flags and a person decides: the page gets
  # `absent_since` (cleared the moment a listing names it again, reviewed on
  # `/admin/upstream`), and nothing is trashed.
  defp reconcile_deletions(space, dtos) do
    {flagged, _cleared} = Mirror.mark_absent(space, Enum.map(dtos, & &1.id))

    {flagged, suspicion(space, length(dtos), flagged)}
  end

  # A listing that names far fewer pages than the mirror holds has the shape of
  # a permission change, not of a mass deletion: a site that really lost
  # hundreds of pages at once is a catastrophe an operator hears about from
  # people, while a token that lost a group looks exactly like this. Saying so in
  # the run's errors is what turns a silent flag into something a person sees.
  @listing_shrank_floor 0.5
  @listing_shrank_minimum 5

  defp suspicion(space, listed, flagged) do
    held = Mirror.count_pages(space.id)

    if held >= @listing_shrank_minimum and listed < held * @listing_shrank_floor do
      [
        error("space", space.key, {
          :listing_shrank,
          listed: listed,
          held: held,
          flagged: flagged,
          hint: "a permission change looks like this; nothing was trashed"
        })
      ]
    else
      []
    end
  end

  # A snapshot of a real site lists hundreds of thousands of pages, so the run
  # is built around not touching them: existing pages are loaded once as a light
  # index, unchanged pages cost one key lookup, and only pages that changed are
  # rendered and asked for their attachments and comments.
  #
  # `force` says the copies themselves are stale, so nothing is spared: `true` is
  # a whole scope read on request, a set is the pages a comment or a file moved
  # under. Either way the page is written and rendered again, and it is still
  # counted as unchanged — its content did not move, only the copy did.
  defp upsert_entries(dtos, spaces, opts) do
    by_key = Map.new(spaces, &{&1.key, &1})
    forced = Keyword.get(opts, :force, MapSet.new())

    {entries, counts, errors} =
      dtos
      |> Enum.chunk_every(@pages_per_probe)
      |> Enum.reduce({[], %{changed: 0, unchanged: 0}, []}, fn chunk, acc ->
        upsert_chunk(chunk, by_key, forced, opts, acc)
      end)

    {Enum.reverse(entries), counts, errors}
  end

  # One chunk of the listing, with the mirror's rows for exactly those pages.
  #
  # The chunk is what keeps a large space readable: a single `where
  # confluence_id in ^ids` over a space of 300k pages is 300k bind parameters,
  # which Postgres refuses at 65535 and SQLite at 32766, and a query that large
  # is a scan of the mirror whether it answers or not.
  defp upsert_chunk(chunk, by_key, forced, opts, acc) do
    existing = existing_pages(chunk)

    # One statement for the chunk: which of these pages already hold property
    # rows, comments or files. The writers clear what they find, so knowing there
    # is nothing lets them skip it (and the read a file prune opens with).
    presence =
      existing
      |> Map.values()
      |> Enum.map(& &1.db_id)
      |> Mirror.detail_presence()

    Enum.reduce(chunk, acc, fn dto, {entries, counts, errors} ->
      # Both of these read memory, so they can run on every page: a pause must
      # stop a four-page space as promptly as a four-hundred-thousand-page one.
      check_paused!()
      stop_when_the_site_refuses!(errors)

      if rem(counts.changed + counts.unchanged, @cancel_check_every) == 0 do
        check_cancelled!(opts)
        record_progress(opts, counts)
      end

      # The DTO carries the key as the site spells it (`ds` on Data Center);
      # the mirror's spaces are keyed by their normalised identity (`DS`).
      case Map.fetch(by_key, Space.normalise_key(dto.space_key)) do
        {:ok, space} ->
          previous = Map.get(existing, dto.id)

          case upsert_page_record(space, dto, previous,
                 force: forced?(forced, dto.id),
                 presence: page_presence(presence, previous)
               ) do
            {:ok, :unchanged} ->
              {entries, Map.update!(counts, :unchanged, &(&1 + 1)), errors}

            {:ok, entry} ->
              {[entry | entries], count_entry(counts, entry), errors}

            {:error, reason} ->
              {entries, counts, [error("page", dto.id, reason) | errors]}
          end

        :error ->
          {entries, counts, [error("page", dto.id, {:unknown_space, dto.space_key}) | errors]}
      end
    end)
  end

  # A page re-read only because a comment or a file moved is not a changed page:
  # its content was already current. Counting it as changed is how a quiet site
  # ends up looking busy.
  defp count_entry(counts, %{change: :unchanged}), do: Map.update!(counts, :unchanged, &(&1 + 1))
  defp count_entry(counts, _entry), do: Map.update!(counts, :changed, &(&1 + 1))

  # What the chunk's presence read said about this page. A page the mirror does
  # not hold (or a caller that did not look) says nothing, and the writers then
  # clear unconditionally — the read is a shortcut, never an assumption.
  defp page_presence(_presence, nil), do: nil
  defp page_presence(presence, previous), do: Map.get(presence, previous.db_id)

  # `force` is `true` when the whole scope was read on request, and a set of page
  # ids when a comment or a file moved under those pages.
  defp forced?(true, _confluence_id), do: true
  defp forced?(%MapSet{} = ids, confluence_id), do: MapSet.member?(ids, confluence_id)
  defp forced?(_no_force, _confluence_id), do: false

  # Only the fields change detection needs: a page body can be megabytes, and
  # keeping 400k of them in memory to compare them would defeat the purpose.
  # Confluence bumps the version on every edit, which is the signal we need.
  # The pages in hand, and only those: a snapshot walks every space, and asking
  # the table for its whole contents once per space is a full scan each time
  # plus a map of the entire mirror held while a handful of ids are looked up.
  # `confluence_id` is unique, so this is one index probe per page listed.
  defp existing_pages(dtos) do
    ids = Enum.map(dtos, & &1.id)

    from(p in Page,
      where: p.confluence_id in ^ids,
      select:
        {p.confluence_id, p.version_number, p.title, p.type, not is_nil(p.body_export),
         p.deleted_at, p.deleted_reason, p.absent_since, p.subtype, p.synced_at,
         p.render_revision, p.live_embeds, p.external_url, p.id, p.labels}
    )
    |> Repo.all()
    |> Map.new(fn {id, version, title, type, rendered?, deleted_at, reason, absent_since, subtype,
                   synced_at, render_revision, live_embeds, external_url, db_id, labels} ->
      current? = is_nil(absent_since) and (is_nil(deleted_at) or reason == "manual")

      {id,
       light(%{
         db_id: db_id,
         deleted_at: deleted_at,
         deleted_reason: reason,
         version_number: version,
         title: title,
         type: type,
         rendered?: rendered?,
         current?: current?,
         subtype: subtype,
         live_embeds: live_embeds,
         synced_at: synced_at,
         render_revision: render_revision,
         external_url: external_url,
         # Read so that the label write can be skipped when the site's list is
         # the one the row already carries; the column is a page's labels, not
         # its body, so it costs the chunk a name or two.
         labels: labels
       })}
    end)
  end

  # The few fields a change decision needs, read either from the listing query
  # above or from a page the caller already holds. The address is here for the
  # same reason as the rest: a row that needs nothing but a new address must not
  # be loaded to find that out.
  defp light(
         %{
           version_number: version,
           title: title,
           type: type,
           rendered?: rendered?,
           current?: current?,
           subtype: subtype,
           live_embeds: live_embeds,
           synced_at: synced_at,
           render_revision: render_revision,
           external_url: external_url
         } = row
       ) do
    Map.merge(row, %{
      version_number: version,
      title: title,
      type: type,
      rendered?: rendered?,
      current?: current?,
      subtype: subtype,
      live_embeds: live_embeds,
      synced_at: synced_at,
      render_revision: render_revision,
      external_url: external_url
    })
  end

  defp light(%Page{} = page) do
    light(%{
      db_id: page.id,
      deleted_at: page.deleted_at,
      deleted_reason: page.deleted_reason,
      version_number: page.version_number,
      title: page.title,
      type: page.type,
      rendered?: not is_nil(page.body_export),
      current?:
        is_nil(page.absent_since) and
          (is_nil(page.deleted_at) or page.deleted_reason == "manual"),
      subtype: page.subtype,
      live_embeds: page.live_embeds,
      synced_at: page.synced_at,
      render_revision: page.render_revision,
      external_url: page.external_url,
      labels: page.labels
    })
  end

  defp light(nil), do: nil

  defp upsert_page_record(space, dto, previous, opts) do
    attrs = page_attrs(dto)
    force? = Keyword.get(opts, :force, false)

    case change_of(previous, attrs, force?) do
      :unchanged when not force? ->
        {:ok, readdress(dto, previous, attrs)}

      change ->
        # A page the mirror has never held has nothing to replace, and a page the
        # chunk's presence read found empty has nothing to clear either: the
        # DELETE each writer would open with cannot remove a row.
        fresh? = change == :created
        presence = Keyword.get(opts, :presence)

        Repo.transaction(fn ->
          # The version moved, so the details are stale by definition, and the
          # mark is cleared by the page's own write: `pages_awaiting_details`
          # reads NULL, so a page whose detail pass was stopped is read again by
          # the next run instead of keeping a new body beside old comments. A
          # second UPDATE of the row just written was a round trip a page.
          page = must!(Mirror.upsert_page(space, attrs, page: previous, details_stale: true))
          page = replace_labels_if_changed(page, dto, previous, fresh?)
          # Labels and properties are stored before any page renders, so label
          # listings and property reports in a snapshot see the whole run.
          must!(
            Mirror.replace_properties(page, PageProperties.parse(dto.body.storage),
              nothing_to_clear: fresh? or nothing_there?(presence, :properties)
            )
          )

          %{
            space: space,
            dto: dto,
            page: page,
            change: change,
            previous_version: previous && previous.version_number,
            presence: presence
          }
        end)
    end
  end

  # What the chunk's presence read said about this page. `true` means the mirror
  # holds nothing of that kind, so the statement that clears it has nothing to
  # find; `nil` — the caller did not look, or the mirror does not hold the page —
  # is "I do not know", and every writer keeps clearing.
  defp nothing_there?(presence, key), do: is_map(presence) and Map.get(presence, key) == false

  # A page whose labels the site did not change needs nothing written: the last
  # sync of this page wrote the join rows and the array together, and both are
  # this mirror's only writers. Which matters because rewriting them is four
  # statements — delete the join rows, read the label ids, insert them back, set
  # the array — and a page that changed its body is the ordinary incremental
  # page (docs/performance.md).
  defp replace_labels_if_changed(page, dto, previous, fresh?) do
    wanted = Mirror.prepare_labels(dto[:labels] || [])

    if previous && previous.labels == wanted do
      page
    else
      must!(Mirror.replace_labels(page, dto.labels, nothing_to_clear: fresh?))
    end
  end

  # A page's address belongs to the site it was read from, and a site moves
  # without its pages moving: a workspace re-pointed at another address of the
  # same wiki — a reverse proxy renamed, a Data Center install standing in for
  # the Cloud site it was restored from — would otherwise leave every row saying
  # where the page *used* to live, and "View original" sends a reader to the
  # wrong site for as long as the page itself does not change.
  #
  # Nothing about the content moved here, so the row keeps its version, its body,
  # its local timestamps and the run's count of unchanged pages; only the address
  # is written again, as one column. A site that says nothing about the address
  # leaves the one the row has: what the mirror does not know, it does not forget.
  defp readdress(dto, previous, %{external_url: url})
       when is_binary(url) and url != "" and previous.external_url != url do
    Repo.update_all(from(p in Page, where: p.confluence_id == ^dto.id),
      set: [external_url: url]
    )

    :unchanged
  end

  defp readdress(_dto, _previous, _attrs), do: :unchanged

  defp change_of(nil, _attrs, _force?), do: :created

  defp change_of(previous, attrs, force?) do
    # A live doc is edited continuously by design, so its version moves constantly
    # and each move would be a full read, render and detail pass for a body that
    # differs only in the typing. A page that embeds a database, a board or a deck
    # has the same problem from the other side: the embedded content moves and the
    # page does not. The mirror reads both at most every
    # `sync.live_doc_refresh_seconds` and leaves the copy it has alone until then
    # — which is why such a page says how old its copy is. A forced read has
    # already happened, so it judges the change it found.
    if live_doc_fresh?(previous) and not force? do
      :unchanged
    else
      if differs?(previous, attrs), do: :updated, else: :unchanged
    end
  end

  # A page is behind the site when any of the things a render reads moved, or when
  # the mirror holds it as something other than a current page. The revision test
  # is here because a corrected renderer must reach pages nobody edited; the
  # `current?` test because Confluence does not bump a version when it restores a
  # page from its trash, so the version test alone would leave it dead for good.
  # A page an administrator trashed stays `current?` on purpose: a sync does not
  # undo a person's decision, and rewriting it every run would say it had.
  defp differs?(previous, attrs) do
    previous.version_number != attrs.version_number or
      previous.title != attrs.title or
      previous.type != attrs.type or
      not previous.rendered? or
      previous.render_revision != attrs.render_revision or
      not previous.current?
  end

  # A page DTO as the row it becomes. Public so the scale fixture
  # (`ConfluencePhxMirror.Synthetic`) can write the same row without the
  # per-page pipeline; keeping one mapping is what stops a benchmark from
  # measuring a table shape no sync ever produces.
  @doc false
  def page_attrs(dto) do
    %{
      confluence_id: dto.id,
      type: dto.type,
      status: dto.status,
      # A source that has no live docs (the demo snapshot, a test double) says
      # nothing, which is the same as "an ordinary page".
      subtype: Map.get(dto, :subtype),
      title: dto.title,
      slug: Page.slugify(dto.title),
      author_name: dto.version.by.display_name,
      author_account_id: dto.version.by.account_id,
      body_storage: dto.body.storage,
      render_revision: Renderer.revision(),
      live_embeds: embeds?(dto.body.storage),
      ancestors: dto.ancestors,
      version_number: dto.version.number,
      version_message: dto.version.message,
      external_url: dto.url,
      external_created_at: dto.created_at,
      external_updated_at: dto.updated_at,
      synced_at: now()
    }
  end

  # A page that embeds a database, a board or a deck draws content with a version
  # of its own: somebody adds a row and the page is untouched. The flag is read
  # from the storage the page arrived with, which is where an embed is declared.
  defp embeds?(storage) when is_binary(storage), do: String.contains?(storage, "native-embed:")
  defp embeds?(_storage), do: false

  @doc """
  Whether a page was read recently enough to leave alone.

  Two kinds of page move without their own version: a live doc, which several
  people edit at once, and a page that embeds content with a version of its own —
  a database whose rows change, a board, a deck. A mirror that took every move
  would re-read, re-render and re-index a body for a copy it already tells readers
  is a snapshot. So both are read at most once per
  `sync.live_doc_refresh_seconds`; an administrator's resync is how somebody says
  "now".

  Takes a page or the light row `change_of/2` works from, and answers `false`
  for anything that is neither a rendered live doc nor a rendered embed.
  """
  @spec live_doc_fresh?(map() | nil) :: boolean()
  def live_doc_fresh?(%{rendered?: true, synced_at: %DateTime{} = synced_at} = page) do
    refreshed? = Map.get(page, :subtype) == "live" or Map.get(page, :live_embeds) == true

    refreshed? and DateTime.diff(now(), synced_at) < Settings.live_doc_refresh_seconds()
  end

  def live_doc_fresh?(_page), do: false

  defp resolve_trees(spaces) do
    Enum.each(Enum.uniq_by(spaces, & &1.id), &Mirror.resolve_parents/1)
  end

  # ---------------------------------------------------------------------------
  # Rendering, labels, links, attachments, comments
  # ---------------------------------------------------------------------------

  defp sync_details(source, entries, index, opts) do
    # Who watches these pages, in one statement for the batch: a page's own
    # subscribers were one read per page, and most pages have none.
    opts =
      Keyword.put(
        opts,
        :subscriptions,
        Notifications.subscriptions_for_pages(Enum.map(entries, & &1.page))
      )

    initial =
      {%{
         "attachments" => 0,
         "attachments_downloaded" => 0,
         "comments" => 0,
         "links" => 0,
         "notifications" => 0
       }, []}

    entries
    |> Task.async_stream(&render_entry_safely(source, &1, index, opts),
      max_concurrency: concurrency(),
      timeout: :infinity,
      # In the order the entries were given, so a task that died can still be
      # named: an exit carries no identity of its own, and "a page failed" with
      # no page is a report nobody can act on.
      ordered: true
    )
    |> Enum.zip(entries)
    # Counted as they are read, not as they are started: the number a phase writes
    # to its row is pages whose details are on disk.
    |> Enum.zip_with(Enum.with_index(entries, 1), fn {answer, entry}, {_entry, done} ->
      {answer, entry, done}
    end)
    |> Enum.reduce(initial, fn
      {{:ok, {:ok, page_stats, entry_errors}}, _entry, done}, {stats, errors} ->
        errors = errors ++ entry_errors
        stop_when_the_site_refuses!(errors)
        stats = merge_stats(stats, page_stats)
        record_details_progress(done, stats, errors, opts)
        {stats, errors}

      {{:ok, {:error, reason, dto}}, _entry, done}, {stats, errors} ->
        Log.add(:warn, "page failed: #{dto.title}", page: dto.id, reason: format_error(reason))
        errors = [error("page", dto.id, reason) | errors]
        stop_when_the_site_refuses!(errors)
        record_details_progress(done, stats, errors, opts)
        {stats, errors}

      {{:ok, {:crashed, exception, stacktrace, dto}}, _entry, done}, {stats, errors} ->
        Log.add(:warn, "page failed: #{dto.title}",
          page: dto.id,
          reason: Exception.message(exception)
        )

        errors = [
          error(
            "page",
            dto.id,
            "the page crashed: #{Exception.message(exception)}",
            Exception.format_stacktrace(stacktrace)
          )
          | errors
        ]

        record_details_progress(done, stats, errors, opts)
        {stats, errors}

      # A page's task died rather than answered. A stop is not this: it ends the
      # run, and the reduce never sees it (the task's exit takes this process
      # with it, and the parent records the reason).
      {{:exit, reason}, entry, done}, {stats, errors} ->
        Log.add(:warn, "page failed: #{entry.dto.title}",
          page: entry.dto.id,
          reason: format_error(reason)
        )

        errors = [error("page", entry.dto.id, {:exit, format_error(reason)}) | errors]
        record_details_progress(done, stats, errors, opts)
        {stats, errors}
    end)
  end

  # The run row is the screen's state, so a phase that takes minutes says how far
  # it has got while it is still running: every tenth page, the same counters the
  # phase will write at its end go to the row, and the announcement on the sync
  # topic carries them to every open page. The final write is unchanged.
  defp record_details_progress(done, stats, errors, opts) do
    if rem(done, @cancel_check_every) == 0 do
      record_stats(
        opts,
        %{
          "phase" => "details",
          "details_relisted" => done,
          "attachments" => stats["attachments"],
          "attachments_downloaded" => stats["attachments_downloaded"],
          "comments" => stats["comments"],
          "links" => stats["links"],
          "errors_so_far" => length(errors)
        }
      )
    end
  end

  # One page's crash is one page's error, because the next page has nothing to
  # do with it: the tasks these pages run in are linked to this process, so
  # without this a single raise — a renderer bug, a malformed body — took the
  # whole run with it, and the record could not even say which page. A stop is
  # not a crash and is not rescued here: it is an exit, it is wanted, and it
  # takes the run with it.
  defp render_entry_safely(source, entry, index, opts) do
    render_entry(source, entry, index, opts)
  rescue
    error -> {:crashed, error, __STACKTRACE__, entry.dto}
  end

  # Detail work is network-bound (one attachments and one comments call per
  # changed page), so a handful run at once; the source's rate limiter still
  # paces the requests.
  defp concurrency, do: Settings.sync_concurrency()

  defp render_entry(source, %{dto: dto, page: page} = entry, index, opts) do
    check_cancelled!(opts)

    case fetch_restrictions(source, page) do
      # Nothing is written, so the page keeps the restrictions it already had:
      # a page stored as "open" because the answer was lost is the one mistake
      # a mirror must not make.
      {:error, reason} -> {:error, {:restrictions, reason}, dto}
      read -> render_page(source, entry, index, opts, read)
    end
  end

  # ---------------------------------------------------------------------------
  # What a stranger may be shown
  # ---------------------------------------------------------------------------

  # One stored body is served to every reader, so a body that may not name people
  # is drawn from the body Confluence serves a stranger — the same markup, with
  # the names and faces removed — and every other page from the signed-in
  # rendering. The question is `Publishing.identities_in_space?/1`, the one the
  # renderers ask, so a body and its macros agree about who may be named.
  # Before this the mirror assumed the two renderings were alike; the site's own
  # `anonymous_export_view` is where that is checked.
  defp export_body(dto, space) do
    if Publishing.identities_in_space?(space.key),
      do: dto.body.export_view,
      else: anonymous_rendering(dto)
  end

  # A site that answers with nothing is not a reason to store an empty body.
  defp anonymous_rendering(dto) do
    case Map.get(dto.body, :anonymous_export_view) do
      body when is_binary(body) and body != "" -> body
      _absent -> dto.body.export_view
    end
  end

  # Whether the listing should carry that second rendering at all. It is one more
  # rendering inside the same response, so it is asked for only where a page in it
  # could have to be nameless: the space's own key when there is one, and "could
  # any space be nameless" for a query that spans them.
  defp anonymous_body(opts, space_key) do
    Keyword.put(opts, :anonymous_body?, not identities_allowed?(space_key))
  end

  defp identities_allowed?(nil), do: Publishing.identities_anywhere?()
  defp identities_allowed?(space_key), do: Publishing.identities_in_space?(space_key)

  defp render_page(
         source,
         %{space: space, dto: dto, page: page, change: change, presence: presence},
         index,
         opts,
         restrictions
       ) do
    {attachments, attachment_errors} = mirror_attachments(source, space, page)
    attachment_map = Map.new(attachments, &attachment_ref(space, page, &1))

    # What the detail pass is allowed to assume: the chunk's presence read said
    # whether this page holds any comments or file rows at all (a page the run
    # just inserted holds none by construction).
    opts =
      opts
      |> Keyword.put(:new_page?, change == :created)
      |> Keyword.put(:presence, presence)

    context = %{
      page: page,
      space_key: space.key,
      base_url: site_origin(dto.url),
      pages: index,
      attachments: attachment_map,
      attachment_lookup: &Mirror.attachment_ref/2,
      attachment_title_lookup: &Mirror.attachment_ref_on_page/3,
      title_lookup: &Mirror.page_ref_by_title/2,
      space_lookup: &Mirror.get_space_by_key/1,
      person_lookup: &Mirror.person_page?/1,
      storage: dto.body.storage
    }

    rendered =
      Renderer.render(Emoticons.from_storage(export_body(dto, space), dto.body.storage), context)

    with {:ok, read} <-
           read_page_details(source, page, rendered, attachments, restrictions),
         # The page comes back from the write as a page; saying so here is what
         # keeps it one for the mailer below instead of a map that happens to
         # have the same keys.
         {:ok, {%Page{} = page, comments, pruned}} <-
           store_details(page, space, read, context, source, opts) do
      # Blobs go after the commit: a crash between the two leaves an
      # unreferenced file, which is harmless, never a row pointing at nothing.
      discard_blobs(pruned)

      # The page is on disk whole, so a tab still reading the old copy can be
      # told — offered a reload, never given one.
      PageUpdates.page_synced(page)

      # The mailer reads `page.space.key`, and the page was read without its
      # space loaded, so it is attached here. Spelled as a struct update, so the
      # page stays a `%Page{}` — for the mailer's own head and for both type
      # checkers, which otherwise see a plain map from here on.
      page = %Page{page | space: space}
      {notifications, notification_errors} = notify(change, page, opts)
      audit_change(change, page, space, dto)

      {:ok,
       %{
         "attachments" => length(attachments),
         "attachments_downloaded" => Enum.count(attachments, & &1.downloaded?),
         "comments" => comments.count,
         "links" => length(rendered.links),
         "notifications" => notifications
       },
       attachment_errors ++
         comments.errors ++ notification_errors}
    else
      {:error, reason} -> {:error, reason, dto}
    end
  end

  # Everything the write needs, read before the transaction opens: reading
  # inside it would hold a connection open for the duration of a network call.
  defp read_page_details(source, page, rendered, attachments, restrictions) do
    with {:ok, comment_dtos} <- source.comments(page.confluence_id, []) do
      {:ok,
       %{
         rendered: rendered,
         comments: comment_dtos,
         attachments: attachments,
         restrictions: restrictions
       }}
    end
  end

  # The details of one page, in one transaction. A run can be stopped at any
  # instant (see `run_work/4`), so the page's text, links, comments and the mark
  # that says its details were read move together. The stop is checked here,
  # inside the transaction: what was written before the request is rolled back
  # with it, and the page waits in the backlog for the next run.
  @spec store_details(Page.t(), Space.t(), map(), map(), module(), keyword()) ::
          {:ok, {Page.t(), [Comment.t()], [Attachment.t()]}} | {:error, term()}
  defp store_details(page, space, read, context, source, opts) do
    Repo.transaction(fn ->
      check_cancelled!(opts)

      page = must!(store_rendered_page(page, read.rendered, space, read.attachments))
      must!(Mirror.replace_links(page, read.rendered.links, index: context.pages))
      :ok = apply_restrictions(page, read.restrictions)

      comments = must!(store_comments(read.comments, source, space, page, context, opts))

      kept = Enum.map(read.attachments, & &1.confluence_id) ++ comments.attachment_ids
      pruned = delete_attachments(page, kept, opts)

      :ok = Mirror.mark_details_synced(page)
      {page, comments, pruned}
    end)
  end

  defp must!({:ok, value}), do: value
  defp must!({:error, reason}), do: Repo.rollback(reason)

  # A page's read restrictions decide access before its space does, so they are
  # synced per page; a source that cannot read them says nothing at all. The
  # read happens before the page's transaction; the write is inside it.
  #
  # "Cannot read them" and "there are none" are different answers and must not
  # share a shape: `{:ok, []}` is Confluence saying anyone may read the page, and
  # a failure written as an empty list would make a restricted page public.
  defp fetch_restrictions(source, page) do
    if function_exported?(source, :restrictions, 2) do
      source.restrictions(page.confluence_id, [])
    else
      :unsupported
    end
  end

  defp apply_restrictions(_page, :unsupported), do: :ok

  defp apply_restrictions(page, {:ok, restrictions}) do
    must!(Mirror.replace_page_restrictions(page, restrictions))
    :ok
  end

  # Dynamic macros are resolved from the mirror, so the stored body and its
  # search text both contain what a reader actually sees.
  defp store_rendered_page(page, rendered, space, attachments) do
    export = DynamicContent.expand(rendered.html, %{space: space, page: page})
    text = Renderer.plain_text(export)

    Mirror.update_rendered(page, %{
      body_export: export,
      body_text: text,
      search_text: search_text(text, page, space, attachments),
      synced_at: now()
    })
  end

  # A page's labels or properties change what label listings and property
  # reports show. Expansion is idempotent (the marker stays in the body), so
  # every page carrying a marker is simply re-expanded in place.
  defp refresh_dynamic_pages(opts) do
    Enum.each(Mirror.pages_with_dynamic_content(), fn page ->
      stop_requested!(opts)
      export = DynamicContent.expand(page.body_export, %{space: page.space, page: page})
      text = Renderer.plain_text(export)

      Mirror.update_rendered(page, %{
        body_export: export,
        body_text: text,
        search_text: search_text(text, page, page.space, Mirror.attachments(page)),
        synced_at: now()
      })
    end)
  end

  # A page that links a page, a blog post or a file it did not have yet is
  # rendered before its target is in the mirror, and the first pass leaves that
  # link pointing at the source. The mirror recorded each such link with the id
  # it was waiting for, so the pages that need a second look are the ones that
  # linked what this run just wrote — a lookup, not a scan, and no cap.
  defp relink_links(entries, opts) do
    entries
    |> Enum.map(&written_id/1)
    |> Relink.run(opts)

    :ok
  end

  # A run hands its entries; the single-page path hands the id it wrote.
  defp written_id(%{dto: %{id: id}}), do: id
  defp written_id(%{confluence_id: id}), do: id

  defp notify(:unchanged, _page, _opts), do: {0, []}

  defp notify(change, page, opts) do
    results = Notifications.page_changed(page, change, subscriptions: subscribers_of(page, opts))

    notification_errors =
      results
      |> Enum.filter(&match?({:error, _}, &1))
      |> Enum.map(fn {:error, reason} -> error("notification", page.confluence_id, reason) end)

    {length(results) - length(notification_errors), notification_errors}
  rescue
    error -> {0, [error("notification", page.confluence_id, Exception.message(error))]}
  end

  # What the batch's own read said about this page, when the batch read at all:
  # `nil` is "not looked", and `page_changed/3` then asks per page itself.
  defp subscribers_of(page, opts) do
    case Keyword.get(opts, :subscriptions) do
      nil -> nil
      subscriptions -> Map.get(subscriptions, page.id)
    end
  end

  # Text search covers every field a reader is likely to remember: body, labels,
  # author, space and attachment filenames. Title is weighted separately by the
  # generated tsvector column.
  #
  # Public so the scale fixture (`ConfluencePhxMirror.Synthetic`) can store the
  # same searchable text without going through the per-page pipeline; a fixture
  # whose pages were only findable by title would make full-text search look
  # like it worked.
  @doc false
  def search_text(body_text, page, space, attachments) do
    [
      body_text,
      Enum.join(page.labels, " "),
      page.author_name,
      space.name,
      space.key,
      Enum.map_join(attachments, " ", & &1.filename)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  # A reference is keyed by the page and the filename, because that is what a
  # download URL names — even for a file that lives in a comment: Confluence's
  # export view rewrites a comment's image to
  # `/download/attachments/<page id>/<file>`, so the page is the owner the
  # markup claims and the id the mirror has to match.
  defp attachment_ref(space, page, attachment) do
    {{page.confluence_id, attachment.filename},
     %{
       confluence_id: attachment.confluence_id,
       page_confluence_id: page.confluence_id,
       space_key: space.key,
       filename: attachment.filename
     }}
  end

  defp mirror_attachments(source, space, page) do
    case source.attachments(page.confluence_id, []) do
      {:ok, attachment_dtos} ->
        {attachments, errors} =
          Enum.map_reduce(attachment_dtos, [], fn dto, errors ->
            case mirror_attachment(source, space, page, dto, nil) do
              {:ok, attachment} -> {attachment, errors}
              {:error, reason} -> {nil, [error("attachment", dto.id, reason) | errors]}
            end
          end)

        {Enum.reject(attachments, &is_nil/1), errors}

      {:error, reason} ->
        {[], [error("attachments", page.confluence_id, reason)]}
    end
  end

  # Attachments deleted in Confluence must disappear from the mirror too. Their
  # rows go in the page's transaction; the blob is removed after it commits, so
  # a crash can only leave an unreferenced file, never a row pointing at a
  # missing one.
  # One statement for the whole prune, whatever the page lost: a page that dropped
  # four files spent four round trips deleting rows the read above had just named.
  # The read takes the columns the caller logs and discards blobs by, not the row.
  #
  # A page this run inserted, or one the chunk's presence read found holding no
  # file rows, is asked nothing at all: there is no row of its own that this write
  # did not just create, so the answer is empty by construction.
  defp delete_attachments(page, kept_confluence_ids, opts) do
    if Keyword.get(opts, :new_page?, false) or
         nothing_there?(Keyword.get(opts, :presence), :attachments) do
      []
    else
      prune_attachments(page, kept_confluence_ids)
    end
  end

  defp prune_attachments(page, kept_confluence_ids) do
    stale =
      Repo.all(
        from a in Attachment,
          where: a.page_id == ^page.id and a.confluence_id not in ^kept_confluence_ids,
          select: struct(a, [:id, :confluence_id, :filename, :blob_key, :page_id])
      )

    ids = Enum.map(stale, & &1.id)

    if ids != [] do
      Repo.delete_all(from a in Attachment, where: a.id in ^ids)
    end

    stale
  end

  defp discard_blobs(attachments) do
    Enum.each(attachments, fn attachment ->
      if attachment.blob_key, do: Store.delete(attachment.blob_key)

      Log.add(:warn, "attachment pruned: #{attachment.filename}",
        attachment: attachment.confluence_id,
        page: attachment.page_id
      )
    end)
  end

  defp mirror_attachment(source, space, page, dto, comment_id) do
    # Confluence hands out numeric ids on older sites and "att164058" on newer
    # ones; the mirror stores the text form either way.
    confluence_id = to_string(dto.id)
    existing = Repo.get_by(Attachment, confluence_id: confluence_id)

    blob_key = Key.attachment(space.key, page.confluence_id, confluence_id, dto.filename)

    with {:ok, blob_key, downloaded?} <- ensure_blob(source, dto, existing, blob_key) do
      attrs = %{
        confluence_id: confluence_id,
        page_id: page.id,
        comment_id: comment_id,
        filename: dto.filename,
        media_type: dto.media_type,
        byte_size: dto.byte_size,
        version_number: dto.version,
        download_url: dto.download_url,
        blob_key: blob_key,
        sha256: sha256_of(blob_key),
        external_updated_at: dto.updated_at,
        synced_at: now()
      }

      attachment = existing || %Attachment{}

      attachment
      |> Attachment.changeset(attrs)
      |> Repo.insert_or_update()
      |> case do
        {:ok, attachment} ->
          Log.add(:debug, "attachment mirrored: #{dto.filename}",
            attachment: confluence_id,
            page: page.confluence_id,
            downloaded: downloaded?
          )

          {:ok, Map.put(attachment, :downloaded?, downloaded?)}

        {:error, changeset} ->
          {:error, changeset}
      end
    end
  end

  defp ensure_blob(source, dto, existing, blob_key) do
    current? =
      existing && existing.blob_key == blob_key && existing.version_number == dto.version &&
        Store.exists?(blob_key)

    if current? do
      {:ok, blob_key, false}
    else
      with {:ok, data} <- source.attachment_data(dto, []),
           {:ok, _key} <- Store.put(blob_key, data) do
        {:ok, blob_key, true}
      end
    end
  end

  defp sha256_of(nil), do: nil

  defp sha256_of(blob_key) do
    case Store.read(blob_key) do
      {:ok, data} -> :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
      _ -> nil
    end
  end

  # A comment is a row before it is a body: its files belong to it, so the row
  # has to exist before a file can point at it, and the body is rendered once the
  # files are known because the body refers to them.
  # Called inside the page's transaction: the comment rows and bodies, like the
  # page body they annotate, are all-or-nothing.
  defp store_comments(comment_dtos, source, space, page, context, opts) do
    Repo.transaction(fn ->
      known = comments_already_mirrored(page, comment_dtos)

      {kept, attachment_errors} =
        Enum.reduce(comment_dtos, {[], []}, fn dto, {kept, errors} ->
          comment = upsert_comment(dto, page, known)
          {files, file_errors} = mirror_comment_files(source, space, page, comment, dto)
          store_comment_body(comment, dto, files, context, space, page)

          {kept ++ Enum.map(Map.get(dto, :attachments, []), &to_string(&1.id)),
           errors ++ file_errors}
        end)

      # A page this run inserted has no comments to compare with, and one the
      # chunk's presence read found holding none has nothing to clear either.
      unless Keyword.get(opts, :new_page?, false) or
               nothing_there?(Keyword.get(opts, :presence), :comments) do
        delete_stale_comments(page, comment_dtos)
      end

      %{count: length(comment_dtos), attachment_ids: kept, errors: attachment_errors}
    end)
  end

  # The rows this page's comments already have, in one statement: a page with a
  # long thread was a `SELECT` per comment to find the row it was about to
  # update. Nothing is read for a page the site says has no comments, which is
  # most of them.
  defp comments_already_mirrored(_page, []), do: %{}

  defp comments_already_mirrored(page, comment_dtos) do
    ids = Enum.map(comment_dtos, & &1.id)

    from(c in Comment, where: c.page_id == ^page.id and c.confluence_id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.confluence_id, &1})
  end

  defp upsert_comment(dto, page, known) do
    attrs = %{
      confluence_id: dto.id,
      page_id: page.id,
      author_name: dto.author,
      author_account_id: Map.get(dto, :author_account_id),
      external_url: dto.url,
      external_created_at: dto.created_at,
      version_number: Map.get(dto, :version_number),
      external_updated_at: Map.get(dto, :updated_at),
      synced_at: now()
    }

    # A comment's id is the site's, and a comment answers another — so the row is
    # looked for by id, not by the page it arrived with: the fallback matters for
    # a comment this page did not list last time, and costs nothing otherwise.
    comment =
      Map.get(known, dto.id) || Repo.get_by(Comment, confluence_id: dto.id) || %Comment{}

    {:ok, comment} =
      comment
      |> Comment.changeset(attrs)
      |> Repo.insert_or_update()

    resolve_comment_parent(comment, dto.parent_id, known)
    comment
  end

  defp mirror_comment_files(source, space, page, comment, dto) do
    {files, errors} =
      Enum.map_reduce(Map.get(dto, :attachments, []), [], fn file, errors ->
        case mirror_attachment(source, space, page, file, comment.id) do
          {:ok, attachment} -> {attachment, errors}
          {:error, reason} -> {nil, [error("attachment", file.id, reason) | errors]}
        end
      end)

    {Enum.reject(files, &is_nil/1), errors}
  end

  # A comment's files are resolved the same way its own markup resolves them:
  # under the page. The page's own file of the same name wins, which is what
  # Confluence's download route answers for the page too.
  defp store_comment_body(comment, dto, files, context, space, page) do
    refs = Map.new(files, &attachment_ref(space, page, &1))

    rendered =
      Renderer.render(
        Emoticons.from_storage(dto.body_export, Map.get(dto, :body_storage)),
        %{
          context
          | attachments: Map.merge(refs, context.attachments),
            storage: Map.get(dto, :body_storage)
        }
      )

    {:ok, _} =
      comment
      |> Ecto.Changeset.change(body_export: rendered.html, body_text: rendered.text)
      |> Repo.update()

    :ok
  end

  defp delete_stale_comments(page, comments) do
    ids = Enum.map(comments, & &1.id)

    from(c in Comment, where: c.page_id == ^page.id and c.confluence_id not in ^ids)
    |> Repo.delete_all()
  end

  defp resolve_comment_parent(_comment, nil, _known), do: :ok

  defp resolve_comment_parent(comment, parent_confluence_id, known) do
    # A reply's parent is usually another comment of the same page, so the read
    # above has it; a parent that arrived in this same pass is not in that read,
    # and the lookup is what finds the row just written.
    parent =
      Map.get(known, parent_confluence_id) ||
        Repo.get_by(Comment, confluence_id: parent_confluence_id)

    case parent do
      nil -> :ok
      parent -> comment |> Ecto.Changeset.change(parent_id: parent.id) |> Repo.update()
    end
  end

  defp audit_change(:unchanged, _page, _space, _dto), do: :ok

  # One line per changed page: the audit log keeps the run, the live log keeps
  # the detail an operator greps for when a single page looks wrong.
  defp audit_change(change, page, space, _dto) do
    Log.add(:info, "page #{change}: #{page.title}",
      page: page.confluence_id,
      space: space.key,
      version: page.version_number
    )
  end

  defp merge_stats(left, right) do
    Map.merge(left, right, fn _key, a, b -> a + b end)
  end

  # ---------------------------------------------------------------------------
  # Sync run bookkeeping
  # ---------------------------------------------------------------------------

  # A run says why it happened as well as what it did: the trigger is what a
  # reader asks a sync first, and a run nobody asked for has none to show.
  #
  # A retry of the same job continues that job's run rather than opening a
  # second one: the run is what its log lines hang from, so two rows for one
  # press read as two syncs to whoever looks at them afterwards, and split the
  # log in two — the failing attempt's lines land under a run nobody opens.
  defp start_run(source, mode, actor, trigger, opts) do
    # The traffic account covers one run: every call this run makes is counted
    # here and reported when it ends, so a reader never sees yesterday's totals.
    Traffic.reset()

    case resumable_run(opts[:job_id]) do
      nil -> insert_run(source, mode, actor, trigger, opts)
      run -> resume_run(run)
    end
  end

  defp resumable_run(nil), do: nil

  defp resumable_run(job_id) do
    import Ecto.Query

    Repo.one(
      from(run in SyncRun,
        where: run.job_id == ^job_id and run.status == "failed",
        order_by: [desc: run.id],
        limit: 1
      )
    )
  end

  # The failed attempt's own words are kept, because the log that holds them is
  # a view that may have dropped them by the time anyone asks.
  defp resume_run(run) do
    attempts = Map.get(run.stats, "attempts", 1)
    earlier = Map.get(run.stats, "failed_attempts", [])

    {:ok, run} =
      run
      |> SyncRun.changeset(%{
        status: "running",
        finished_at: nil,
        error: nil,
        stats:
          run.stats
          |> Map.put("attempts", attempts + 1)
          |> Map.put("failed_attempts", earlier ++ List.wrap(run.error))
      })
      |> Repo.update()

    announce(run.id)

    run
  end

  defp insert_run(source, mode, actor, trigger, opts) do
    {:ok, run} =
      %SyncRun{}
      |> SyncRun.changeset(%{
        source: source.name(),
        mode: mode_to_string(mode),
        scope: scope_of(mode, opts),
        trigger: trigger,
        job_id: opts[:job_id],
        status: "running",
        started_at: now(),
        stats: %{"attempts" => 1}
      })
      |> Repo.insert()

    Audit.log(
      actor,
      SyncRun.audit_event_started(run, mode, source.name(),
        site: Sites.url(),
        trigger: trigger
      )
    )

    announce(run.id)

    run
  end

  defp finish_run(run, stats, errors, actor, trigger) do
    status = if errors == [], do: "succeeded", else: "partial"

    # The run's own numbers are its window; this is the mirror those numbers
    # were compared against, so "1 listed" can be read next to its real size.
    stats =
      stats
      |> Map.put("total", Mirror.count_pages())
      |> Map.put("errors", normalize_errors(errors))
      |> Map.put("attempts", Map.get(run.stats, "attempts", 1))
      |> Map.put("failed_attempts", Map.get(run.stats, "failed_attempts", []))

    {:ok, run} =
      run
      |> SyncRun.changeset(%{
        status: status,
        finished_at: now(),
        stats: stats,
        error: errors |> List.first() |> format_error()
      })
      |> Repo.update()

    Audit.log(actor, SyncRun.audit_event_finished(run, trigger: trigger))

    announce(run.id)

    # The home page prints the mirror's totals; the reader who arrives after a
    # sync should not be the one who pays for the scans it made stale.
    Mirror.warm_totals()

    Logger.info("sync finished",
      sync_run_id: run.id,
      mode: run.mode,
      source: run.source,
      status: status,
      pages: stats["pages"] || 0,
      attachments: stats["attachments"] || 0,
      errors: length(errors)
    )

    Log.add(
      if(errors == [], do: :info, else: :warn),
      "finished a #{run.mode} sync: " <>
        listing_sentence(stats) <>
        "#{stats["attachments"] || 0} attachments, " <>
        "#{stats["total"]} pages in the mirror, #{length(errors)} errors",
      sync_run_id: run.id
    )

    log_traffic_summary()

    Log.current_run(nil)

    {:ok, run}
  end

  # "1 pages" beside "1 skipped" reads like a lie, because it is one item counted
  # twice under two names. A run says what it listed, how that split, whose
  # details it read, and how big the mirror it compared against is.
  defp listing_sentence(%{"pages" => listed} = stats) when is_integer(listed) do
    "#{listed} listed (#{stats["changed"] || 0} changed, " <>
      "#{stats["unchanged"] || 0} unchanged), " <> details_sentence(stats) <> ", "
  end

  defp listing_sentence(_stats), do: ""

  # The details a run read get their own clause, because a run can spend itself
  # on the backlogs and list nothing: "0 re-read for comments and files" is the
  # account of a run that read exactly those for two hundred pages.
  defp details_sentence(stats) do
    ["#{stats["details_relisted"] || 0} re-read for comments and files" | caught_up_clause(stats)]
    |> Enum.join(", ")
  end

  defp caught_up_clause(%{"details_caught_up" => caught})
       when is_integer(caught) and caught > 0,
       do: ["#{caught} caught up from the backlog"]

  defp caught_up_clause(_stats), do: []

  # The message is what the screens print; the frames are what answers "where"
  # once the log that showed them has rolled over — an Erlang error arrives as a
  # bare `:badarg`, and its trace is the only thing that names the culprit.
  defp fail_run(run, message, stacktrace, trigger) do
    {:ok, run} =
      run
      |> SyncRun.changeset(%{
        status: "failed",
        finished_at: now(),
        error: message,
        stats: Map.put(run.stats, "stacktrace", Exception.format_stacktrace(stacktrace))
      })
      |> Repo.update()

    Log.add(:error, "sync failed: #{message}", sync_run_id: run.id, trigger: trigger)
    log_traffic_summary()
    Log.current_run(nil)

    Audit.log(Audit.system_actor(), SyncRun.audit_event_failed(run, message, trigger: trigger))
  end

  # The lines above are the detail; this is the account. A run that never
  # touched the network (the demo snapshot) has nothing to report.
  defp log_traffic_summary do
    traffic = Traffic.summary()

    if traffic.requests > 0 do
      Log.add(:info, "http: " <> Traffic.describe(traffic),
        kind: :http_summary,
        answers: Traffic.answers(traffic)
      )
    end
  end

  defp normalize_errors(errors) do
    errors
    |> Enum.map(fn err ->
      %{"scope" => err.scope, "id" => err.id, "reason" => format_error(err.reason)}
      |> Map.merge(trace_of(err))
    end)
  end

  # A page that crashed rather than answered keeps its frames: the message says
  # what, and the trace says where — the same pair a failed run records.
  defp trace_of(%{trace: trace}) when is_binary(trace), do: %{"trace" => trace}
  defp trace_of(_error), do: %{}

  defp error(scope, id, reason), do: %{scope: scope, id: id, reason: reason}

  defp error(scope, id, reason, trace),
    do: %{scope: scope, id: id, reason: reason, trace: trace}

  defp format_error(nil), do: nil
  defp format_error(%{reason: reason}), do: format_error(reason)
  defp format_error(reason) when is_binary(reason), do: reason

  # A run's row is read by a person, so its failure is the same sentence the
  # window shows: `Confluence.ErrorText` holds the vocabulary for both.
  defp format_error(reason), do: ConfluencePhxMirror.Confluence.ErrorText.describe(reason)

  defp mode_to_string(:snapshot), do: "snapshot"
  defp mode_to_string(:incremental), do: "incremental"
  defp mode_to_string(:space), do: "space"
  defp mode_to_string(:people), do: "people"
  defp mode_to_string(:page), do: "page"

  # What a run covers. The mode says how it was asked for and the scope says
  # what that amounts to — one space's key, one page's id — so a run of a space
  # can be read without opening the job that asked for it.
  defp scope_of(:space, opts), do: "space #{Keyword.fetch!(opts, :space_key)}"
  defp scope_of(:page, opts), do: "page #{Keyword.fetch!(opts, :confluence_id)}"
  defp scope_of(:people, _opts), do: "identities and groups"

  defp scope_of(:incremental, opts) do
    if identities?(opts),
      do: "whole site, what changed",
      else: "whole site, what changed — without users and groups"
  end

  defp scope_of(_mode, opts) do
    if identities?(opts),
      do: "whole site",
      else: "whole site — without users and groups"
  end

  defp default_since do
    # The cadence, not a constant: a run at the schedule's own interval cannot
    # leave a page between two of them.
    interval = Settings.sync_interval_seconds()
    lookback = Settings.sync_lookback_seconds()
    DateTime.add(DateTime.utc_now(), -max(interval, lookback), :second)
  end

  defp site_origin(nil), do: nil

  defp site_origin(url) do
    uri = URI.parse(url)
    %{uri | path: nil, query: nil, fragment: nil} |> URI.to_string() |> String.trim_trailing("/")
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
