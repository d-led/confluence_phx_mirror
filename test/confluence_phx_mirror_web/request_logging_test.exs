defmodule ConfluencePhxMirrorWeb.RequestLoggingTest do
  @moduledoc """
  A request line is a message to the logger, a format and a write to whatever
  collects the container's stdout, once per request — invisible at a page a
  second and a measurable share of a load test's wall time. A release therefore
  writes none of them unless its deployment asks (`CM_LOG_REQUESTS`), while
  development and the suite keep them; and a health probe is never one, whichever
  way the switch is set.

  Not async: the switch is application environment, and the writer is a telemetry
  handler attached to the whole node.
  """

  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias ConfluencePhxMirror.TestConfig

  test "a release writes no request lines by default" do
    assert release_config("CM_LOG_REQUESTS", nil)[:confluence_phx_mirror][:log_requests] == false
  end

  test "CM_LOG_REQUESTS=1 writes them, and 0 keeps them out" do
    assert release_config("CM_LOG_REQUESTS", "1")[:confluence_phx_mirror][:log_requests]
    refute release_config("CM_LOG_REQUESTS", "0")[:confluence_phx_mirror][:log_requests]
  end

  test "development and the suite keep them" do
    assert Config.Reader.read!("config/runtime.exs", env: :test)[:confluence_phx_mirror][
             :log_requests
           ]
  end

  test "a request is written when this deployment asked for one", %{conn: conn} do
    with_log_requests(true, fn ->
      assert capture_log(fn -> get(conn, ~p"/") end) =~ "GET / 200 in "
    end)
  end

  test "and not when it did not", %{conn: conn} do
    with_log_requests(false, fn ->
      refute capture_log(fn -> get(conn, ~p"/") end) =~ "GET / "
    end)
  end

  # The probe asks every fifteen seconds and already answers the question a
  # monitor acts on: a line per probe is the log stream, and no line is healthy.
  test "a health probe is never a request line", %{conn: conn} do
    with_log_requests(true, fn ->
      refute capture_log(fn -> get(conn, ~p"/health") end) =~ "GET /health"
    end)
  end

  # The release's own runtime configuration, read for one environment. That is
  # what a container boots with, so it is the default this deployment gets.
  defp release_config(variable, value) do
    previous = System.get_env(variable)

    System.put_env("DATABASE_URL", "ecto://user:pass@localhost/mirror")
    System.put_env("SECRET_KEY_BASE", "a-test-secret")
    if value, do: System.put_env(variable, value), else: System.delete_env(variable)

    on_exit(fn ->
      System.delete_env("DATABASE_URL")
      System.delete_env("SECRET_KEY_BASE")

      case previous do
        nil -> System.delete_env(variable)
        was -> System.put_env(variable, was)
      end
    end)

    Config.Reader.read!("config/runtime.exs", env: :prod)
  end

  defp with_log_requests(value, fun) do
    TestConfig.put(:log_requests, value)
    level = Logger.level()

    # The suite runs at `:warning` to keep its own output readable, and the line
    # under test is an `:info`. A case that watches for it has to let info
    # through, and put the level back for the rest of the run.
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    fun.()
  end
end
