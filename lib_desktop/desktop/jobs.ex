defmodule ConfluencePhxMirror.Desktop.Jobs do
  @moduledoc """
  The tool's mirror, as the jobs the mirror already has.

  A run is a `SpaceWorker` on the `sync` queue: the same worker an administrator
  presses *Sync* for on a deployment, doing the same work through `Sync.run/2` —
  one row in `sync_runs`, the gate that keeps two runs apart, retries while the
  site is flaky, and a cancel that stops at the next page.

  The tool used to have a second copy of that loop: a task under a supervisor,
  writing the same rows in the same order. It could not be cancelled, left no
  record of itself, and died with the window — three failures that all came from
  being a copy. So the copy is gone: this module enqueues, reads the run, and
  asks it to stop; the writing stays the server's, unchanged.

  What is the tool's own is the *decision*: which spaces a person chose, and the
  words a window says while the queue works. One run at a time is the queue's
  (`queues: [sync: 1]` in `config/desktop.exs`), not a flag kept here.
  """

  import Ecto.Query

  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Confluence.Traffic
  alias ConfluencePhxMirror.Desktop.Spaces
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Mirror.Space
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{SpaceWorker, SyncRun}
  alias Oban.Job

  # Who asked. A run's trigger is the first thing an operator reads, and in a
  # window there is nobody to name: the person is whoever is at the machine.
  @actor {:system, "the desktop tool"}
  @trigger "the desktop tool"

  # The states in which a job is still going to be performed.
  @waiting ~w(available scheduled retryable executing)

  # How Oban names a worker in `oban_jobs.worker`: the module without the
  # `Elixir.` prefix.
  @worker inspect(SpaceWorker)

  @type state :: :idle | :queued | :running | :done | :cancelled | :error

  @typedoc """
  What the mirror screen shows: the run the tool last asked for, and whether the
  queue still holds more of them.
  """
  @type status :: %{
          state: state(),
          run_id: integer() | nil,
          label: String.t() | nil,
          done: non_neg_integer(),
          calls: non_neg_integer(),
          queued: non_neg_integer(),
          error: String.t() | nil
        }

  @doc """
  Mirrors `space_keys`, in the order given, under `label` in the window's words.

  A space already waiting or running is not queued again, and the press still
  queues the others: the mirror reads one space at a time, so pressing "queue"
  while a run is going is the ordinary way to add to the queue. `:already_queued`
  is the answer when there was nothing left to add. `:nothing_to_do` is a start
  with no space in it, `:list_loading` is a start while the space list is still
  being fetched (nothing is known about any key yet, so nothing may be acted on),
  `{:personal_space, key}` is somebody's `~account` space — the tool does not
  mirror one unless the deployment takes personal spaces at all — and
  `{:unknown_space, key}` is a space the site does not list: recording that one
  would leave the workspace configured for a space that is not there, and running
  it would invent an empty one.

  Every key given becomes part of the configuration (`remember: true`), which is
  what a press on a screen means. A whole-site sync reads that set
  (`Sync.SpaceScope`), so what a person pressed is what the next run holds.

  `force: true` is the caret beside a press: the same spaces, read again whether
  or not the site moved them. It costs a page read each, so it is never the
  default — an ordinary press copies what changed and says so.
  """
  @spec start_mirror([String.t() | nil], String.t(), keyword()) ::
          {:ok, :started}
          | {:error,
             :already_queued
             | :nothing_to_do
             | :list_loading
             | {:personal_space, String.t()}
             | {:unknown_space, String.t()}
             | term()}
  def start_mirror(space_keys, _label, opts \\ []) do
    keys = space_keys |> Enum.reject(&blank?/1) |> Enum.uniq()

    cond do
      keys == [] ->
        {:error, :nothing_to_do}

      spaces() == :loading ->
        {:error, :list_loading}

      personal = Enum.find(keys, &refused_personal?/1) ->
        {:error, {:personal_space, personal}}

      unknown = Enum.find(keys, &(not known?(&1))) ->
        {:error, {:unknown_space, unknown}}

      true ->
        enqueue_fresh(keys, Keyword.get(opts, :remember, true), Keyword.get(opts, :force, false))
    end
  end

  # A space already waiting or running is not queued a second time — a run is one
  # job per space, and pressing twice must not mirror it twice. Everything else is
  # queued now, *including while another space is running*: the queue is serial
  # (`queues: [sync: 1]` in `config/desktop.exs`), so "queue" means exactly what
  # the screen's own words say it means. The gate this replaces refused the whole
  # press while anything was going, which made "Queue all 4 spaces" queue none of
  # them — with no word about it.
  defp enqueue_fresh(keys, remember?, force?) do
    case Enum.reject(keys, &queued?/1) do
      [] -> {:error, :already_queued}
      fresh -> enqueue(fresh, remember?, force?)
    end
  end

  defp queued?(space_key), do: waiting_jobs(space_key) != []

  @doc """
  What the mirror is doing, read from the record rather than remembered here.

  A run left `running` by a node that is gone is settled first
  (`Sync.abandon_abandoned_runs/0`): a window that shows a run nobody is doing
  has no way past it.
  """
  @spec status() :: status()
  def status do
    Sync.abandon_abandoned_runs()

    run = latest_run()
    waiting = queued()

    %{
      state: state(run, waiting),
      run_id: run && run.id,
      label: label(run),
      done: pages(run),
      calls: calls(),
      queued: waiting,
      error: run && run.error
    }
  end

  # A run's cost in requests, which is the number that says whether the mirror
  # is being kind to the site. `Traffic` counts them from the first call of the
  # run; a status read before it is started has nothing to report.
  defp calls do
    if Process.whereis(Traffic), do: Traffic.summary().requests, else: 0
  end

  @doc """
  Stops what the tool started: the jobs still waiting, and the run in flight.

  Both, and in that order: emptying the queue first is what makes "stop" mean
  stop — a bulk run of a hundred spaces would otherwise cancel the one in flight
  and start the next one a moment later.

  Answers how many things were stopped. A run stops at its next page — the same
  cancel an administrator's screen asks for — so the answer is "asked", and the
  row it leaves says the outcome.
  """
  @spec cancel() :: {:ok, non_neg_integer()}
  def cancel do
    waiting = cancel_queued()

    stopped =
      case running_run() do
        %SyncRun{id: id} ->
          _ = Sync.cancel(id, @actor)
          1

        nil ->
          0
      end

    {:ok, waiting + stopped}
  end

  # ---------------------------------------------------------------------------
  # Queueing
  # ---------------------------------------------------------------------------

  # Whether the site lists this space. The window already holds the list — it is
  # what the picker draws — so the question is answered from memory; a list that
  # never arrived is asked for once, because a refusal must be about the site and
  # not about what the window happened to have cached.
  defp known?(key) do
    case spaces() do
      {:ok, spaces} -> Enum.any?(spaces, &(&1.key == key))
      _not_known_yet -> false
    end
  end

  defp spaces do
    case ConfluencePhxMirror.Desktop.Spaces.list() do
      {:ok, spaces} -> {:ok, spaces}
      _loading_or_failed -> Source.source().spaces([])
    end
  end

  defp enqueue(keys, remember?, force?) do
    if remember?, do: Enum.each(keys, &Sync.SpaceScope.add(&1, Audit.system_actor()))

    args =
      if force?, do: %{"force" => true, "trigger" => @trigger}, else: %{"trigger" => @trigger}

    results =
      Enum.map(keys, fn key ->
        # The mirror's own spelling, not the site's: a job identifies the space,
        # and one space queued as `ds` and again as `DS` would be two jobs for it
        # (the worker's `unique` reads the arguments as written). The site's
        # spelling is read off the row when the run asks it for pages.
        Sync.enqueue(SpaceWorker, Map.put(args, "space_key", Space.normalise_key(key)))
      end)

    # One job that would not go is no reason to keep the others out of the
    # queue; it is an error only when none of them went.
    if Enum.any?(results, &match?({:ok, _job}, &1)) do
      {:ok, :started}
    else
      Enum.find_value(results, {:ok, :started}, &error_of/1)
    end
  end

  # Somebody's `~account` space is not a thing this mirror takes unless it was
  # told to (`Sync.personal_spaces?/0`). The list already leaves one out; this is
  # the decision, for a tab rendered before that was so, and it reads the sync's
  # own switch rather than a second copy of the rule.
  defp refused_personal?(key), do: not Sync.personal_spaces?() and Spaces.personal?(key)

  defp error_of({:error, reason}), do: {:error, reason}
  defp error_of(_ok), do: nil

  defp cancel_queued do
    Job
    |> where([j], j.worker == ^@worker and j.state in ^@waiting)
    |> select([j], j.id)
    |> Repo.all()
    |> Enum.count(fn id -> match?({:ok, _job}, Sync.cancel_queued(id, @actor)) end)
  end

  # ---------------------------------------------------------------------------
  # One space
  # ---------------------------------------------------------------------------

  @doc """
  Stops one space: the job waiting for it, and the run going for it.

  Per space because a bulk run is a queue of them — a person who named four and
  meant three should not have to stop all four, and the row they are looking at
  is the one they want stopped.

  The running run stops at its next page, like every other cancel (the answer is
  "asked"; the row the run leaves says what happened), and a run that is waiting
  never starts.
  """
  @spec stop_space(String.t()) :: {:ok, non_neg_integer()}
  def stop_space(space_key) when is_binary(space_key) do
    waiting =
      Enum.count(waiting_jobs(space_key), &match?({:ok, _job}, Sync.cancel_queued(&1.id, @actor)))

    stopped =
      space_key
      |> running_runs()
      |> Enum.count(fn run ->
        match?({:ok, _run}, Sync.cancel(run.id, @actor))
      end)

    {:ok, waiting + stopped}
  end

  @doc """
  The spaces with something in the queue or in flight, in keys.

  What the spaces screen draws a *Stop* beside: a control that stops a space
  nothing is doing is a control that does nothing.
  """
  @spec working() :: MapSet.t(String.t())
  def working do
    Job
    |> where([j], j.worker == ^@worker and j.state in ^@waiting)
    |> select([j], j.args)
    |> Repo.all()
    |> Enum.reduce(MapSet.new(), fn args, keys ->
      case args["space_key"] do
        key when is_binary(key) -> MapSet.put(keys, Space.normalise_key(key))
        _whole_site -> keys
      end
    end)
  end

  # By the mirror's spelling of the key, whichever spelling the job carries: a
  # Data Center site lists `ds` and the catalogue stores `DS`, and a Stop that
  # could not find its own job would be a control that does nothing.
  defp waiting_jobs(space_key) do
    wanted = Space.normalise_key(space_key)

    Job
    |> where([j], j.worker == ^@worker and j.state in ^@waiting)
    |> Repo.all()
    |> Enum.filter(&(Space.normalise_key(&1.args["space_key"]) == wanted))
  end

  # A run says which job it is doing, and the job says which space it is: the
  # run's own scope is the words a person reads, not a key to match on.
  defp running_runs(space_key) do
    job_ids = waiting_jobs(space_key) |> Enum.map(& &1.id)

    case job_ids do
      [] -> []
      ids -> Repo.all(from r in SyncRun, where: r.job_id in ^ids and r.status == "running")
    end
  end

  # ---------------------------------------------------------------------------
  # Reading it back
  # ---------------------------------------------------------------------------

  defp running_run do
    Repo.one(
      from r in SyncRun,
        where: r.status == "running",
        order_by: [desc: r.started_at],
        limit: 1
    )
  end

  defp latest_run do
    Repo.one(from r in SyncRun, order_by: [desc: r.started_at], limit: 1)
  end

  defp queued do
    Repo.aggregate(
      from(j in Job, where: j.worker == ^@worker and j.state in ^@waiting),
      :count
    )
  end

  # A run in flight outranks one waiting; a run that finished outranks nothing
  # only while the queue is empty — after a bulk start the window says "queued"
  # between two spaces, not "done".
  defp state(%SyncRun{status: "running"}, _queued), do: :running
  defp state(_run, queued) when queued > 0, do: :queued
  defp state(%SyncRun{status: status}, _queued) when status in ~w(succeeded partial), do: :done
  defp state(%SyncRun{status: "cancelled"}, _queued), do: :cancelled
  defp state(%SyncRun{status: "failed"}, _queued), do: :error
  defp state(_run, _queued), do: :idle

  # A run's scope is the space it read; a run with no scope is the site's.
  defp label(nil), do: nil
  defp label(%SyncRun{scope: scope}) when is_binary(scope) and scope != "", do: scope
  defp label(%SyncRun{}), do: "the site"

  defp pages(nil), do: 0
  defp pages(%SyncRun{stats: stats}), do: (stats || %{})["pages"] || 0

  defp blank?(value), do: value in [nil, ""]
end
