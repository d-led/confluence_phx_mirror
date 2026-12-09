defmodule ConfluencePhxMirror.Sync.Log do
  @moduledoc """
  The live log of what a sync is doing, as it does it.

  A snapshot of a real site copies hundreds of pages and files, and the only
  useful answer to "why is this page wrong?" is the line that mentions it. Those
  lines must not go into the audit log — an operator reading the audit log wants
  decisions, not copies — so they go here: a bounded, in-memory log that anyone
  can watch at `/admin/sync-log`.

  Every entry is broadcast on `topic/0` for open pages and kept in a ring buffer
  so a page opened mid-run still shows the last few hundred lines. The console
  gets the same entry through `Logger`, because a deployed mirror has no browser
  attached to it.

  A run's calls to Confluence are entries too (`kind: :http`), one line per
  attempt, so the page is a real stream of what went over the wire rather than
  a summary of it. They are written at `:debug`, which keeps them out of the
  console but in the page.
  """

  use GenServer

  require Logger

  @topic "sync:log"
  @limit 400

  @type level :: :debug | :info | :warn | :error

  @typedoc """
  What a line is about: the sync's own progress (`:sync`), one call to
  Confluence (`:http`), or the account of a run's calls (`:http_summary`).
  """
  @type kind :: :sync | :http | :http_summary

  @type entry :: %{
          id: integer(),
          at: DateTime.t(),
          level: level(),
          kind: kind(),
          message: String.t(),
          run_id: integer() | nil,
          details: map()
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The topic every new entry is broadcast on."
  def topic, do: @topic

  @doc """
  Records one line of sync activity.

  Returns `:ok` immediately: logging must never slow down or break a sync. The
  entry inherits the run that is in flight, so the page can group lines by run
  without the pipeline threading an id through every step.
  """
  @spec add(level(), String.t(), keyword() | map()) :: :ok
  def add(level, message, details \\ %{}) do
    details = Map.new(details)

    to_console(logger_level(level), message, Map.to_list(details))

    GenServer.cast(__MODULE__, {:append, level, message, details})
  end

  # A line goes to the ring and to the console, and only the console is allowed
  # to be missing. On the desktop the console is a pipe the window reads: when it
  # goes away, the very next write raises `:badarg` from `:erlang.display_string`
  # (cause `:epipe`) *in the process that wrote the line*, which is how a sync
  # once died in a page's task, seven frames below anything it had done. The ring
  # still gets the line, so the page and the run's own log are unaffected.
  defp to_console(level, message, metadata) do
    Logger.log(level, message, metadata)
    :ok
  catch
    _kind, _reason -> :ok
  end

  @doc "Marks the run its following lines belong to (or `nil` to end it)."
  @spec current_run(integer() | nil) :: :ok
  def current_run(run_id), do: GenServer.cast(__MODULE__, {:run, run_id})

  @type counts :: %{level() => non_neg_integer()}

  @typedoc """
  What an open page needs to draw the log: the lines themselves, how many the
  ring holds, and how many of each level are among them.
  """
  @type tally :: %{counts: counts(), held: non_neg_integer()}

  @doc "The entries kept in memory, newest last."
  @spec entries() :: [entry()]
  def entries, do: GenServer.call(__MODULE__, :entries)

  @doc "The entries kept in memory with their counts, in one call."
  @spec snapshot() :: %{entries: [entry()], counts: counts(), held: non_neg_integer()}
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)

  @doc "How many lines the log keeps; a page showing the tail shows this many."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "Forgets everything kept in memory. The log is a view, not a record."
  @spec clear() :: :ok
  def clear, do: GenServer.cast(__MODULE__, :clear)

  @impl true
  def init(_opts),
    do: {:ok, %{entries: :queue.new(), counts: empty_counts(), held: 0, run_id: nil}}

  @impl true
  def handle_cast({:append, level, message, details}, state) do
    {kind, details} = Map.pop(details, :kind, :sync)

    entry = %{
      id: System.unique_integer([:monotonic, :positive]),
      at: DateTime.utc_now(),
      level: level,
      kind: kind,
      message: message,
      run_id: details[:sync_run_id] || state.run_id,
      details: Map.drop(details, [:sync_run_id, :message])
    }

    state = keep(state, entry)
    Phoenix.PubSub.broadcast(ConfluencePhxMirror.PubSub, @topic, {:sync_log, entry, tally(state)})

    {:noreply, state}
  end

  def handle_cast({:run, run_id}, state), do: {:noreply, %{state | run_id: run_id}}

  def handle_cast(:clear, state) do
    {:noreply, %{state | entries: :queue.new(), counts: empty_counts(), held: 0}}
  end

  @impl true
  def handle_call(:entries, _from, state), do: {:reply, :queue.to_list(state.entries), state}

  def handle_call(:snapshot, _from, state) do
    {:reply, Map.put(tally(state), :entries, :queue.to_list(state.entries)), state}
  end

  defp tally(state), do: %{counts: state.counts, held: state.held}

  # A ring with its counts kept as lines come in and go out: a page watching the
  # log asks "how many warnings so far?" on every line, and counting four
  # hundred entries each time is how a log becomes the expensive part of a sync.
  #
  # The window sheds its oldest *ordinary* line first. A site that refuses a
  # thousand calls writes more lines than the window holds, and the lines a
  # reader opens the page to find are the errors: a storm of them used to push
  # every error out of the window and leave a page that said the run failed with
  # nothing on it to say why.
  defp keep(state, entry) do
    counts = Map.update!(state.counts, entry.level, &(&1 + 1))
    entries = :queue.in(entry, state.entries)

    if state.held < @limit do
      %{state | entries: entries, counts: counts, held: state.held + 1}
    else
      shed(%{state | entries: entries, counts: counts}, entries)
    end
  end

  defp shed(state, entries) do
    case :queue.out(entries) do
      # The ordinary case: the oldest line is not one of the lines kept.
      {{:value, %{level: :error} = _kept}, _rest} -> shed_first_ordinary(state, entries)
      {{:value, leaving}, rest} -> drop(state, rest, leaving)
    end
  end

  # Only while the front of the window is an error: the oldest line that is not
  # one has to go instead, wherever it is. Walking the window here is what keeps
  # the walk out of the ordinary case above.
  defp shed_first_ordinary(state, entries) do
    lines = :queue.to_list(entries)
    # A window of nothing but errors keeps its newest, as it did before.
    index = Enum.find_index(lines, &(&1.level != :error)) || 0
    {leaving, kept} = List.pop_at(lines, index)

    drop(state, :queue.from_list(kept), leaving)
  end

  defp drop(state, entries, leaving) do
    %{
      state
      | entries: entries,
        counts: Map.update!(state.counts, leaving.level, &(&1 - 1))
    }
  end

  defp empty_counts, do: %{debug: 0, info: 0, warn: 0, error: 0}

  defp logger_level(:debug), do: :debug
  defp logger_level(:info), do: :info
  defp logger_level(:warn), do: :warning
  defp logger_level(:error), do: :error
end
