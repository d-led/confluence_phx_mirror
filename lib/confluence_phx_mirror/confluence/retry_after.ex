defmodule ConfluencePhxMirror.Confluence.RetryAfter do
  @moduledoc """
  How long the site asked to be left alone, read from the headers it sent with a
  `429`.

  `Retry-After` is the header the specifications name, and it carries either a
  number of seconds or an HTTP date. Rate-limiting proxies put in front of
  Confluence often publish `X-RateLimit-Reset` instead, as an instant (epoch
  seconds, sometimes milliseconds) or as a countdown. A client that ignores both
  turns "come back in two minutes" into an ask in a quarter of a second, which is
  how one refusal becomes a storm of them — and a `429` whose headers were
  dropped looks exactly like a `429` that carried none, in the log and in the
  diagnosis.

  So this module is the one reader of those headers: the number it found is named
  in the log line, and a site that named nothing is reported as having named
  nothing rather than guessed at silently.
  """

  # In the order they are trusted: the header the specifications name first, then
  # the ones proxies publish.
  @reset_headers [
    "x-ratelimit-reset",
    "x-rate-limit-reset",
    "ratelimit-reset",
    "x-ratelimit-reset-seconds"
  ]

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # No countdown is a billion, and no epoch is under a hundred million: the size
  # of the number says which unit the site published.
  @epoch_seconds_floor 100_000_000
  @epoch_milliseconds_floor 1_000_000_000_000

  @doc """
  The wait the site named, in milliseconds, and the header that named it.

  `:none` when the site named no wait — which is not the same as "no wait".
  """
  @spec wait(map()) :: {:ok, non_neg_integer(), String.t()} | :none
  def wait(headers) when is_map(headers) do
    case retry_after(header(headers, "retry-after")) do
      :none -> reset(headers)
      named -> named
    end
  end

  @doc "The same answer as a clause for a log line, so a throttle says what the site said."
  @spec note({:ok, non_neg_integer(), String.t()} | :none) :: String.t()
  def note({:ok, wait_ms, header}), do: ", the site asked for #{wait_ms} ms (#{header})"
  def note(:none), do: ", the site named no wait"

  defp retry_after(nil), do: :none

  defp retry_after(value) do
    case seconds(value) do
      {:ok, seconds} -> {:ok, seconds * 1000, "retry-after"}
      :error -> date_wait(value)
    end
  end

  # A date in the past means "now": the site's clock and this one disagree, and
  # the disagreement is not a reason to keep the request waiting.
  #
  # `Wed, 21 Oct 2015 07:28:00 GMT` is the one form a `Retry-After` date is
  # published in, and it is parsed here rather than through `:httpd_util` — that
  # would put an application this tool never uses into every release to read four
  # fields.
  defp date_wait(value) do
    with [_, day, month, year, time | _rest] <-
           String.split(String.trim(value), " ", trim: true),
         {:ok, at} <- instant(day, month, year, time) do
      {:ok, max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0), "retry-after"}
    else
      _not_a_date -> :none
    end
  end

  defp instant(day, month, year, time) do
    with {day, ""} <- Integer.parse(day),
         {year, ""} <- Integer.parse(year),
         {:ok, month} <- month_number(month),
         {:ok, date} <- Date.new(year, month, day),
         {:ok, time} <- Time.from_iso8601(time) do
      {:ok, DateTime.new!(date, time, "Etc/UTC")}
    else
      _not_a_date -> :error
    end
  end

  defp month_number(name) do
    case Enum.find_index(@months, &(&1 == name)) do
      nil -> :error
      index -> {:ok, index + 1}
    end
  end

  defp reset(headers) do
    Enum.find_value(@reset_headers, :none, fn name ->
      case header(headers, name) do
        nil -> nil
        value -> reset_wait(value, name)
      end
    end)
  end

  defp reset_wait(value, name) do
    case seconds(value) do
      {:ok, published} when published >= @epoch_milliseconds_floor ->
        {:ok, max(published - System.system_time(:millisecond), 0), name}

      {:ok, published} when published >= @epoch_seconds_floor ->
        {:ok, max(published * 1000 - System.system_time(:millisecond), 0), name}

      {:ok, countdown} ->
        {:ok, countdown * 1000, name}

      :error ->
        :none
    end
  end

  defp seconds(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> {:ok, seconds}
      _not_a_number -> :error
    end
  end

  defp seconds(_absent), do: :error

  defp header(headers, name) do
    case Map.get(headers, name) do
      [value | _rest] -> value
      value when is_binary(value) -> value
      _absent -> nil
    end
  end
end
