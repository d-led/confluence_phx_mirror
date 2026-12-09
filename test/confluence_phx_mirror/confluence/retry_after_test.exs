defmodule ConfluencePhxMirror.Confluence.RetryAfterTest do
  @moduledoc """
  When the site says it will be ready again.

  A `429` is supposed to carry the number, but "supposed to" is doing a lot of
  work: Data Center installs publish `Retry-After` in seconds, a proxy in front of
  one publishes `X-RateLimit-Reset` as an instant or a countdown, and some
  answers carry neither. Each of those is a different wait, and the one thing
  that must never happen is a refusal read as "retry immediately".
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Confluence.RetryAfter

  test "a number of seconds is the wait the site named" do
    assert RetryAfter.wait(%{"retry-after" => ["120"]}) == {:ok, 120_000, "retry-after"}
  end

  # The specifications allow a date as well as a countdown, and a client that
  # reads only the number treats a correctly-formed answer as no answer at all.
  test "a date is the wait the site named" do
    at = DateTime.add(DateTime.utc_now(), 90, :second) |> http_date()

    assert {:ok, wait_ms, "retry-after"} = RetryAfter.wait(%{"retry-after" => [at]})
    assert wait_ms > 60_000
    assert wait_ms <= 90_000
  end

  test "a date that has already passed is no wait at all, not a refusal to wait" do
    at = http_date(DateTime.add(DateTime.utc_now(), -300, :second))

    assert RetryAfter.wait(%{"retry-after" => [at]}) == {:ok, 0, "retry-after"}
  end

  test "a reset instant in epoch seconds is a wait from now" do
    at = System.system_time(:second) + 60

    assert {:ok, wait_ms, "x-ratelimit-reset"} =
             RetryAfter.wait(%{"x-ratelimit-reset" => [Integer.to_string(at)]})

    assert wait_ms in 55_000..60_000
  end

  test "a reset instant in epoch milliseconds is the same instant, not a century away" do
    at = System.system_time(:millisecond) + 45_000

    assert {:ok, wait_ms, "x-ratelimit-reset"} =
             RetryAfter.wait(%{"x-ratelimit-reset" => [Integer.to_string(at)]})

    assert wait_ms in 40_000..45_000
  end

  test "a reset countdown is seconds, however small" do
    assert RetryAfter.wait(%{"x-ratelimit-reset" => ["30"]}) ==
             {:ok, 30_000, "x-ratelimit-reset"}
  end

  test "the header the specifications name is preferred over a proxy's" do
    headers = %{"retry-after" => ["5"], "x-ratelimit-reset" => ["300"]}

    assert RetryAfter.wait(headers) == {:ok, 5_000, "retry-after"}
  end

  test "a site that names nothing says nothing" do
    assert RetryAfter.wait(%{}) == :none
    assert RetryAfter.wait(%{"retry-after" => ["not a date"]}) == :none
  end

  # The log line is where the number is visible: a `429` whose headers were read
  # and one that carried none must not look the same in the log.
  test "the note names the number and the header it came from" do
    assert RetryAfter.note(RetryAfter.wait(%{"retry-after" => ["7"]})) ==
             ", the site asked for 7000 ms (retry-after)"

    assert RetryAfter.note(:none) == ", the site named no wait"
  end

  # `Wed, 21 Oct 2015 07:28:00 GMT`
  defp http_date(%DateTime{} = at) do
    at
    |> DateTime.shift_zone!("Etc/UTC")
    |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end
end
