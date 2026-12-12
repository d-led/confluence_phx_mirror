defmodule ConfluencePhxMirror.Auth.DiscoveryTest do
  @moduledoc """
  Where the provider says tokens come from, and how often it is asked.

  The document is fetched once and remembered, because a fetch in front of every
  token is a second round trip on the one path that has to be quick — and
  "remembered" is only worth anything if a test proves the second call does not
  reach the provider.
  """

  # The memory is one ETS table for the node, so these run one at a time.
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Auth.Discovery

  @issuer "https://id.example.test"

  setup do
    Discovery.forget(@issuer)
    on_exit(fn -> Discovery.forget(@issuer) end)
  end

  test "the endpoint is read from the document the issuer publishes" do
    stub(fn conn ->
      assert conn.request_path == "/.well-known/openid-configuration"
      Req.Test.json(conn, %{"token_endpoint" => "https://id.example.test/token"})
    end)

    assert Discovery.token_endpoint(@issuer, opts()) == {:ok, "https://id.example.test/token"}
  end

  test "a trailing slash names the same issuer" do
    stub(fn conn ->
      assert conn.request_path == "/.well-known/openid-configuration"
      Req.Test.json(conn, %{"token_endpoint" => "https://id.example.test/token"})
    end)

    assert Discovery.token_endpoint(@issuer <> "/", opts()) ==
             {:ok, "https://id.example.test/token"}

    # And the second spelling is answered from what the first one stored.
    assert Discovery.token_endpoint(@issuer, opts()) == {:ok, "https://id.example.test/token"}
  end

  test "the provider is asked once, and the answer is remembered" do
    asked = :counters.new(1, [])

    stub(fn conn ->
      :counters.add(asked, 1, 1)
      Req.Test.json(conn, %{"token_endpoint" => "https://id.example.test/token"})
    end)

    assert {:ok, _} = Discovery.token_endpoint(@issuer, opts())
    assert {:ok, _} = Discovery.token_endpoint(@issuer, opts())

    assert :counters.get(asked, 1) == 1
  end

  # An operator whose provider moved the endpoint means "ask again", and a
  # restart is not a tool an operator has in the middle of the day.
  test "a rediscovery asks again instead of answering from memory" do
    stub(fn conn ->
      Req.Test.json(conn, %{"token_endpoint" => "https://id.example.test/token"})
    end)

    assert {:ok, _} = Discovery.token_endpoint(@issuer, opts())

    stub(fn conn ->
      Req.Test.json(conn, %{"token_endpoint" => "https://new.example.test/token"})
    end)

    assert Discovery.rediscover(@issuer, opts()) == {:ok, "https://new.example.test/token"}
    assert Discovery.token_endpoint(@issuer, opts()) == {:ok, "https://new.example.test/token"}
  end

  test "a document that names no endpoint is refused rather than guessed" do
    stub(fn conn -> Req.Test.json(conn, %{"issuer" => @issuer}) end)

    assert Discovery.token_endpoint(@issuer, opts()) == {:error, :token_endpoint_not_published}
  end

  # A login page or a proxy's error is not a document, and "no token endpoint"
  # would send an operator looking in the wrong place.
  test "an answer that is not a document says what came back" do
    stub(fn conn -> Plug.Conn.send_resp(conn, 200, "<html>login</html>") end)

    assert {:error, {:discovery_body, body}} = Discovery.token_endpoint(@issuer, opts())
    assert body =~ "login"
  end

  test "a refused document reports the status it was refused with" do
    stub(fn conn -> Plug.Conn.send_resp(conn, 503, "") end)

    assert Discovery.token_endpoint(@issuer, opts()) == {:error, {:discovery, 503}}
  end

  test "an unreachable provider is a transport error" do
    stub(fn conn -> Req.Test.transport_error(conn, :timeout) end)

    assert {:error, {:discovery_transport, %Req.TransportError{reason: :timeout}}} =
             Discovery.token_endpoint(@issuer, opts())
  end

  defp opts, do: [plug: {Req.Test, __MODULE__}]

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)
end
