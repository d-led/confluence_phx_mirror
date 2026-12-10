defmodule ConfluencePhxMirror.Desktop.EndpointConfigTest do
  @moduledoc """
  What the window's endpoint is told: where it listens, and whose sockets it
  answers.

  The tool runs on loopback, and loopback has three spellings — `127.0.0.1`,
  `localhost`, `[::1]`. Phoenix's default origin check compares a socket's
  `Origin` header with `url[:host]`, so the two spellings that are not that one
  are refused with a 403, and the parts of the shell that arrive on the socket —
  who is here, the switcher's list, the Watch control — stay empty with nothing
  in the page to say why. `:conn` compares against the connection that answered
  instead: same scheme, host and port, however it was spelled.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Desktop.Application

  test "the sockets answer for the host the browser used" do
    assert Application.endpoint_config(4040)[:check_origin] == :conn
  end

  test "the listener is loopback, on the port the launcher chose, and no second one" do
    config = Application.endpoint_config(4040)

    assert config[:http] == [ip: {127, 0, 0, 1}, port: 4040]
    assert config[:url] == [host: "127.0.0.1", port: 4040, scheme: "http"]
    assert config[:server] == false
  end

  test "each launch signs its session with a key of its own" do
    refute Application.endpoint_config(4040)[:secret_key_base] ==
             Application.endpoint_config(4141)[:secret_key_base]
  end
end
