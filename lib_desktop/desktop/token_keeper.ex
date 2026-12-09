defmodule ConfluencePhxMirror.Desktop.TokenKeeper do
  @moduledoc """
  Keeps an application's token fresh without anybody asking.

  A client-credentials token has a lifetime — an hour, typically — and the client
  reads whatever token it is handed per request. So the token is fetched at boot,
  and again before it stops working: a mirror that synced for an hour and then
  answered `401` on every request until somebody restarted it would be a tool
  that fails, from a reader's side, exactly like one that was never configured.

  The renewal is early rather than on time (`@renew_before`), because a token that
  expires between two requests is a failed sync, and asking the provider a minute
  early costs one HTTP request an hour.

  A workspace that signs in with a personal token has nothing here to do: the
  keeper asks `Settings.rotate_token/0`, which answers `:not_configured`, and the
  next check is a long way off.
  """

  use GenServer

  require Logger

  alias ConfluencePhxMirror.Desktop.Settings

  @renew_before 120
  # What a failed exchange waits before asking again: a provider outage must not
  # become a request loop, and an expired token is worth retrying soon.
  @after_failure 30

  @doc "Starts the keeper. It fetches a token as soon as it is up."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Asks for a token now.

  Called when the connection changes — the credentials the keeper needs are the
  ones the person just stored — and by the keeper itself before a token retires.
  """
  @spec refresh() :: :ok
  def refresh do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, :refresh)
    end
  end

  @impl true
  def init(_opts), do: {:ok, %{}, {:continue, :refresh}}

  @impl true
  def handle_continue(:refresh, state), do: {:noreply, rotate(state)}

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, rotate(state)}

  @impl true
  def handle_info(:refresh, state), do: {:noreply, rotate(state)}

  defp rotate(state) do
    case Settings.rotate_token() do
      {:ok, seconds} ->
        ConfluencePhxMirror.Desktop.Health.provider_answered()
        schedule(max(seconds - @renew_before, @after_failure))
        Map.put(state, :expires_in, seconds)

      {:error, :not_configured} ->
        # Not an application's token: nothing to renew, and nothing to say.
        :ok

      {:error, reason} ->
        # The provider's own sentence: "the required field 'scope' is missing"
        # is the repair, and it belongs on the screen as much as in the log.
        sentence = ConfluencePhxMirror.Auth.ClientCredentials.describe(reason)

        ConfluencePhxMirror.Desktop.Health.provider_refused(reason)

        Logger.warning(
          "an application token could not be fetched (#{sentence}); " <>
            "asking again in #{@after_failure} s"
        )

        schedule(@after_failure)
    end

    state
  end

  defp schedule(seconds) do
    _ = Process.send_after(self(), :refresh, seconds * 1_000)
    :ok
  end
end
