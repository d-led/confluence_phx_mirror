defmodule ConfluencePhxMirrorWeb.Plugs.ReaderRateLimitTest do
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.TestConfig

  defp allow_one_request_per_minute do
    TestConfig.put(
      :reader_rate_limit,
      html: [limit: 1, period_ms: 60_000],
      api: [limit: 1, period_ms: 60_000],
      attachments: [limit: 1, period_ms: 60_000]
    )
  end

  defp allow_ten_requests_per_minute do
    TestConfig.put(
      :reader_rate_limit,
      html: [limit: 10, period_ms: 60_000],
      api: [limit: 10, period_ms: 60_000],
      attachments: [limit: 10, period_ms: 60_000]
    )
  end

  defp store(changes), do: Settings.update(changes, {:system, "test"})

  defp reader(peer_ip, forwarded_for \\ nil) do
    conn = %{build_conn() | remote_ip: peer_ip}

    if forwarded_for,
      do: put_req_header(conn, "x-forwarded-for", forwarded_for),
      else: conn
  end

  test "a throttled reader is told when to come back", %{} do
    allow_one_request_per_minute()
    peer = {198, 51, 100, 1}

    assert get(reader(peer), "/").status == 200

    throttled = get(reader(peer), "/")

    assert throttled.status == 429
    assert html_response(throttled, 429) =~ "Try again in"
    assert [retry_after] = get_resp_header(throttled, "retry-after")
    assert String.to_integer(retry_after) >= 1
  end

  test "trusted proxy headers give each reader their own bucket" do
    allow_one_request_per_minute()
    TestConfig.put(:trust_proxy_headers, true)
    peer = {198, 51, 100, 2}

    assert get(reader(peer, "203.0.113.10"), "/").status == 200
    assert get(reader(peer, "203.0.113.11"), "/").status == 200
    assert get(reader(peer, "203.0.113.10"), "/").status == 429
  end

  test "a forged entry ahead of the proxy's own record buys no fresh bucket" do
    allow_one_request_per_minute()
    TestConfig.put(:trust_proxy_headers, true)
    peer = {198, 51, 100, 4}

    assert get(reader(peer, "203.0.113.30"), "/").status == 200
    assert get(reader(peer, "10.9.9.9, 203.0.113.30"), "/").status == 429
  end

  test "proxy headers are ignored unless the deployment trusts them" do
    allow_one_request_per_minute()
    peer = {198, 51, 100, 3}

    assert get(reader(peer, "203.0.113.20"), "/").status == 200
    assert get(reader(peer, "203.0.113.21"), "/").status == 429
  end

  test "a limit of zero leaves the scope alone" do
    TestConfig.put(:reader_rate_limit, html: [limit: 0, period_ms: 60_000])
    peer = {198, 51, 100, 5}

    assert get(reader(peer), "/").status == 200
    assert get(reader(peer), "/").status == 200
  end

  # The deployment says ten a minute; the administrator said one. The figure
  # from the screen is the one the next request is measured against, because the
  # limit is read per request rather than at boot.
  test "a limit changed on the settings screen applies to the next request" do
    allow_ten_requests_per_minute()
    {:ok, _stored} = store(%{"reader.html_limit" => 1})
    peer = {198, 51, 100, 6}

    assert get(reader(peer), "/").status == 200
    assert get(reader(peer), "/").status == 429
  end

  test "a limit stored as zero switches the scope off without a restart" do
    allow_one_request_per_minute()
    {:ok, _stored} = store(%{"reader.html_limit" => 0})
    peer = {198, 51, 100, 7}

    assert get(reader(peer), "/").status == 200
    assert get(reader(peer), "/").status == 200
  end

  # The screens that carry a limit are the screens a limit throttles: a figure
  # too low to read them with must still let the person who set it in.
  test "an administrator is never held to the reader limit" do
    allow_one_request_per_minute()
    admin_peer = {198, 51, 100, 8}
    peer = {198, 51, 100, 9}

    assert get(reader(admin_peer) |> log_in_admin(), "/").status == 200
    assert get(reader(admin_peer) |> log_in_admin(), "/admin/settings").status == 200

    assert get(reader(peer), "/").status == 200
    assert get(reader(peer), "/").status == 429
  end
end
