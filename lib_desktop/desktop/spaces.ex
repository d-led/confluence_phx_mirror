defmodule ConfluencePhxMirror.Desktop.Spaces do
  @moduledoc """
  The space list, kept so the screen never waits on Confluence.

  Asking the source for every space is a network round trip — many of them, on a
  large site — and a request that blocks on it shows a person a blank window and
  no explanation. So the list is fetched in the background, held here, and
  served from memory; the screen says what is happening instead of hanging.

  What it holds is *a list from a place*: the source, and the site that source
  answered for. The tool boots on the bundled sample and switches to the site
  somebody configured, so a list fetched before that switch is the sample's two
  spaces — and a screen that drew them beside the real site's name, with a button
  that would mirror them, is the trap this module closes. The site is half the
  key because two Cloud workspaces share one source module: a list from the site
  somebody left is not an answer about the site they opened. Either way the
  screen says "still fetching", a wait with no controls rather than data.

  A refresh is never run twice at once: two of them would ask the same question
  of the same rate-limited API and arrive in an order nobody chose. The task is
  monitored for the same reason — a fetch that dies without answering would
  otherwise leave the list "loading" for ever, and every mirror start refused
  with it.
  """

  use GenServer

  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Desktop.Settings

  @type listing :: {:ok, [map()]} | :loading | {:error, term()}

  @typedoc """
  What a listing is about: the source that was asked, and the site it answered
  for.
  """
  @type place :: {module(), String.t() | nil}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The list, or the news that it is still being fetched.

  `:loading` also covers a list that came from a place this workspace is no
  longer configured for: it is not an answer to the question being asked.

  Personal (`~account`) spaces are not in it unless the mirror is configured to
  take them (`CM_SYNC_PERSONAL_SPACES=true`, `Sync.personal_spaces?/0`). The
  deployment's picker never offers one, and a listing is what this tool's bulk
  button counts and enumerates — a personal space in the list was a personal
  space mirrored by a press meant for the site.
  """
  @spec list() :: listing()
  def list, do: GenServer.call(__MODULE__, :list)

  @doc "Whether the site lists `key` as somebody's personal space."
  @spec personal?(String.t()) :: boolean()
  def personal?(key) when is_binary(key), do: GenServer.call(__MODULE__, {:personal?, key})

  @doc "Whether a fetch is in flight, and whether a current list is held."
  @spec state() :: %{count: non_neg_integer(), refreshing?: boolean(), loaded?: boolean()}
  def state, do: GenServer.call(__MODULE__, :state)

  @doc "Re-reads the list from the source, in the background."
  @spec refresh() :: :ok
  def refresh do
    GenServer.cast(__MODULE__, :refresh)
    :ok
  end

  @impl true
  def init(_opts) do
    # Nothing is fetched here. At this point the application has not loaded its
    # settings, so `Source.source/0` is still the bundled sample — and a list
    # fetched now would be the sample's spaces, drawn beside the real site and
    # offered for mirroring. `Desktop.Application.after_start/0` asks once the
    # workspace knows its site.
    {:ok, %{spaces: nil, place: nil, error: nil, refreshing?: false, task: nil, asked: nil}}
  end

  @impl true
  def handle_call(:list, _from, state), do: {:reply, answer(state), state}

  def handle_call({:personal?, key}, _from, state) do
    personal =
      case state.spaces do
        nil -> false
        spaces -> current?(state) and Enum.any?(spaces, &(&1.key == key and personal_space?(&1)))
      end

    {:reply, personal, state}
  end

  def handle_call(:state, _from, state) do
    current = current?(state)

    reply = %{
      count: if(current, do: length(offerable(state.spaces)), else: 0),
      refreshing?: state.refreshing?,
      loaded?: current
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, start_refresh(state)}

  @impl true
  def handle_info(:refresh, state), do: {:noreply, start_refresh(state)}

  def handle_info({:loaded, answered, {:ok, spaces}}, state) do
    # The site answered, so whatever it refused before has been repaired — or
    # never happened. The home screen reads this, and it is one record for the
    # site in force: an answer about the site somebody left is not news here.
    if answered == place(), do: ConfluencePhxMirror.Desktop.Health.clear()

    # The answer is the end of the task as far as this module is concerned: a
    # task that has spoken cannot turn its own exit into the failure the screens
    # report. That is how `(noproc)` reached a window — the answer arrived, then
    # the exit did, and the exit won.
    {:noreply,
     %{state | spaces: spaces, place: answered, error: nil, refreshing?: false, task: nil}}
  end

  def handle_info({:loaded, answered, {:error, reason}}, state) do
    # A refusal is the one failure a person can repair from this tool, so it is
    # recorded where the screens read it — for the site in force, since that is
    # the one those screens are about. An outage is not recorded: it is reported
    # and asked again.
    # A failed refresh keeps the list it already had — a site that is briefly
    # unreachable should not empty the screen somebody was working from — but
    # only if that list is the one this place produced. A failure with no list
    # is remembered with its place, so the screen can say what went wrong
    # instead of waiting for ever.
    spaces = if state.place == answered, do: state.spaces, else: nil

    if answered == place() and ConfluencePhxMirror.Desktop.Health.refusal?(reason),
      do: ConfluencePhxMirror.Desktop.Health.auth_refused(reason)

    {:noreply,
     %{state | spaces: spaces, place: answered, error: reason, refreshing?: false, task: nil}}
  end

  # The task says `:loaded` before it exits, so this is normally only the exit —
  # and an answer clears `task`, which is what keeps an exit from replacing it.
  #
  # A fetch that dies having said nothing is reported against the question it was
  # asked: `asked` is the place it went to, because a list "still loading" for
  # ever is the failure that looks like patience.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: ref} = state) do
    if reason == :normal do
      {:noreply, %{state | task: nil}}
    else
      {:noreply, %{state | task: nil, refreshing?: false, error: reason, place: state.asked}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A list is an answer only while the place that produced it is still the one
  # this workspace is configured for. Boot fetches the bundled sample and a saved
  # connection swaps the place; without this the sample's spaces would be drawn
  # beside the real site — and offered for mirroring.
  defp current?(%{spaces: spaces, place: place}),
    do: spaces != nil and place == place()

  # A current list, or the failure that explains why there is none, or "still
  # fetching" — in that order. An answer from a place this workspace is no
  # longer configured for is none of the three: it is the old question.
  defp answer(state) do
    cond do
      current?(state) -> {:ok, offerable(state.spaces)}
      state.error != nil and state.place == place() -> {:error, state.error}
      true -> :loading
    end
  end

  # The source is not enough to say which site a list is about: two Cloud
  # workspaces are both `HttpSource`, and the site somebody left is not the site
  # they opened.
  defp place, do: {Source.source(), Settings.site()}

  # What this window may offer: somebody's personal space is not one of them
  # unless the mirror is configured to take personal spaces at all.
  defp offerable(nil), do: nil

  defp offerable(spaces) do
    if ConfluencePhxMirror.Sync.personal_spaces?(),
      do: spaces,
      else: Enum.reject(spaces, &personal_space?/1)
  end

  defp personal_space?(space), do: Map.get(space, :type) == "personal"

  defp start_refresh(%{refreshing?: true} = state), do: state

  defp start_refresh(state) do
    parent = self()
    asked = place()

    # The place is read inside the task and comes back with the answer, so what
    # is stored is *which* source answered about *which* site — see `current?/1`.
    case Task.Supervisor.start_child(ConfluencePhxMirror.Desktop.TaskSupervisor, fn ->
           {source, site} = place()
           send(parent, {:loaded, {source, site}, source.spaces([])})
         end) do
      {:ok, pid} ->
        %{state | refreshing?: true, task: Process.monitor(pid), asked: asked}

      # Nothing was started, so nothing will answer. Saying "still fetching"
      # forever is the failure that looks like patience.
      {:error, reason} ->
        %{state | error: reason, refreshing?: false, place: asked}
    end
  end
end
