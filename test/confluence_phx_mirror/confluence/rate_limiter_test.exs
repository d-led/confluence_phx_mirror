defmodule ConfluencePhxMirror.Confluence.RateLimiterTest do
  @moduledoc """
  The client-side limiter reports the time it made a call wait, so the sync log
  can show throttling on the call's own line.
  """
  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Confluence.HttpSource
  alias ConfluencePhxMirror.Confluence.RateLimiter

  test "the limiter the application starts runs at the configured pace" do
    configured =
      :confluence_phx_mirror
      |> Application.get_env(HttpSource, [])
      |> Keyword.fetch!(:requests_per_second)

    assert %{bucket: %{rate: rate}} = RateLimiter.state()
    assert rate == configured * 1.0
  end

  test "a call with a free token does not wait" do
    start_supervised!({RateLimiter, name: __MODULE__.Quick, requests_per_second: 1_000, burst: 1})

    assert {:ok, 0} = RateLimiter.acquire(__MODULE__.Quick)
  end

  test "a call that has to wait for a token says how long it waited" do
    start_supervised!({RateLimiter, name: __MODULE__.Slow, requests_per_second: 20, burst: 1})

    assert {:ok, 0} = RateLimiter.acquire(__MODULE__.Slow)
    assert {:ok, waited_ms} = RateLimiter.acquire(__MODULE__.Slow)
    assert waited_ms > 0
  end

  test "without a running limiter nothing is throttled" do
    assert {:ok, 0} = RateLimiter.acquire(__MODULE__.NotRunning)
  end

  # A site's `429` is an answer to the client, not to the one call that read it.
  # The worker that heard it pauses the bucket, so the three that have not been
  # refused yet do not spend the same refusal one at a time.
  test "a throttle heard by one request holds every caller" do
    start_supervised!(
      {RateLimiter, name: __MODULE__.Paused, requests_per_second: 1_000, burst: 10}
    )

    RateLimiter.pause(150, __MODULE__.Paused)
    _ = :sys.get_state(__MODULE__.Paused)

    assert {:ok, waited_ms} = RateLimiter.acquire(__MODULE__.Paused)

    # The limiter answers the time *left*, and a millisecond of the pause has
    # already gone by the time the question reaches it — so "at least 150" is a
    # claim about the clock, not about the pause. What matters is that the pause
    # is honoured, and that it is spent for the caller after this one.
    assert waited_ms >= 140

    assert {:ok, 0} = RateLimiter.acquire(__MODULE__.Paused)
  end

  test "a pause never shortens the one already in force" do
    start_supervised!(
      {RateLimiter, name: __MODULE__.Twice, requests_per_second: 1_000, burst: 10}
    )

    RateLimiter.pause(200, __MODULE__.Twice)
    _ = :sys.get_state(__MODULE__.Twice)
    RateLimiter.pause(5, __MODULE__.Twice)
    _ = :sys.get_state(__MODULE__.Twice)

    assert {:ok, waited_ms} = RateLimiter.acquire(__MODULE__.Twice)
    assert waited_ms >= 190
  end

  test "a pause longer than a request may sit through is capped" do
    start_supervised!(
      {RateLimiter, name: __MODULE__.Capped, requests_per_second: 1_000, burst: 10}
    )

    RateLimiter.pause(3_600_000, __MODULE__.Capped)
    _ = :sys.get_state(__MODULE__.Capped)

    assert %{paused_until: paused_until} = RateLimiter.state(__MODULE__.Capped)
    assert paused_until - System.monotonic_time(:millisecond) <= 60_000
  end
end
