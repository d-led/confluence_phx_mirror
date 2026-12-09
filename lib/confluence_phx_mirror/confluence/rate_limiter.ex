defmodule ConfluencePhxMirror.Confluence.RateLimiter do
  @moduledoc """
  Site-wide, client-side rate limiter for requests to Confluence.

  Confluence Cloud enforces its own API limits: burst limits per second, answered
  with `429` and a `Retry-After`, plus an hourly points quota that governs apps
  rather than the API tokens this client uses. Sending faster than the burst
  limit allows spends the retry budget on throttles instead of pages, so every
  HTTP request the source makes first calls `acquire/0`, which blocks until the
  token bucket has a free token. `CM_REQUESTS_PER_SECOND` and `CM_BURST` set the
  pace; the published limits name no number, and a dedicated site has absorbed
  ~95 requests a second, so the bucket is politeness rather than a ceiling.

  When the limiter is not running (demo source, tests) `acquire/0` is a no-op
  that reports a zero wait.

  A bucket paces the requests this client *chooses* to send; it cannot know what
  the site decided. So a `429` pauses the bucket for everybody — `pause/1` —
  because four workers retrying their own throttles independently is four times
  the pressure that caused the throttle, and the site's answer was addressed to
  the client, not to the one call that happened to read it.
  """

  use GenServer

  alias ConfluencePhxMirror.Confluence.TokenBucket

  @name __MODULE__

  # A pause is the site's own number when it gives one, and nothing a single
  # request can be made to sit through for minutes: past this the run is told to
  # come back later, which is the caller's decision and not this bucket's.
  @max_pause_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @name))
  end

  @doc """
  Blocks until one request may be sent.

  Returns how long the call had to wait for a free token, so the client can
  report throttling on the request's own log line instead of somewhere else.
  """
  @spec acquire(GenServer.server()) :: {:ok, non_neg_integer()}
  def acquire(server \\ @name) do
    case GenServer.whereis(server) do
      nil -> {:ok, 0}
      pid -> GenServer.call(pid, :acquire, :infinity)
    end
  end

  @doc "Current bucket state, useful for diagnostics."
  def state(server \\ @name) do
    case GenServer.whereis(server) do
      nil -> nil
      pid -> GenServer.call(pid, :state)
    end
  end

  @doc """
  Holds every request for `wait_ms`, because the site said to.

  Called where a `429` (or its `Retry-After`) is seen, before the caller waits:
  the wait then belongs to the client rather than to one call, and the workers
  that have not been throttled yet do not spend the same refusal again. A pause
  never shortens one already in force.
  """
  @spec pause(non_neg_integer(), GenServer.server()) :: :ok
  def pause(wait_ms, server \\ @name)

  def pause(wait_ms, server) when wait_ms <= 0 do
    _ = server
    :ok
  end

  def pause(wait_ms, server) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:pause, min(wait_ms, @max_pause_ms)})
    end
  end

  @doc """
  Replaces the pace, keeping the process.

  A pace is a property of the connection — "2 per second" belongs to a
  workspace, not to a launch — and the connection is edited while the tool runs.
  The bucket starts full at the new rate, which is the polite reading of a change:
  the next calls may go at the new speed immediately, and no tokens are carried
  over from the old one.
  """
  @spec configure(number(), pos_integer(), GenServer.server()) :: :ok
  def configure(requests_per_second, burst, server \\ @name) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.call(pid, {:configure, requests_per_second, burst})
    end
  end

  @impl true
  def init(opts) do
    rate = Keyword.get(opts, :requests_per_second, 5)
    burst = Keyword.get(opts, :burst, max(trunc(rate), 1))

    {:ok, %{bucket: TokenBucket.new(rate, burst, now_ms()), paused_until: now_ms()}}
  end

  @impl true
  def handle_call(:acquire, _from, state) do
    {waited_ms, state} = acquire_token(state, 0)
    {:reply, {:ok, waited_ms}, state}
  end

  def handle_call(:state, _from, state), do: {:reply, state, state}

  def handle_call({:configure, rate, burst}, _from, _state) do
    {:reply, :ok, %{bucket: TokenBucket.new(rate, burst, now_ms()), paused_until: now_ms()}}
  end

  @impl true
  def handle_cast({:pause, wait_ms}, state) do
    {:noreply, %{state | paused_until: max(state.paused_until, now_ms() + wait_ms)}}
  end

  # A pause is waited out first and taken out of the bucket afterwards: the
  # tokens that filled while the site was refusing are not a licence to send
  # them all the moment it relents.
  #
  # "Until when" is an instant on the monotonic clock, which is not zero-based:
  # an expired pause is `now`, never `0`, or the next call would sleep until the
  # clock caught up with the epoch.
  defp acquire_token(state, waited_ms) do
    case max(state.paused_until - now_ms(), 0) do
      0 ->
        take_token(state, waited_ms)

      pause ->
        Process.sleep(pause)
        acquire_token(%{state | paused_until: now_ms()}, waited_ms + pause)
    end
  end

  defp take_token(state, waited_ms) do
    case TokenBucket.take(state.bucket, now_ms()) do
      {:ok, bucket} ->
        {waited_ms, %{state | bucket: bucket}}

      {:wait, wait_ms, bucket} ->
        Process.sleep(wait_ms)
        take_token(%{state | bucket: bucket}, waited_ms + wait_ms)
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, @name),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end
end
