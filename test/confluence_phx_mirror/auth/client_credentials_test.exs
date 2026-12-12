defmodule ConfluencePhxMirror.Auth.ClientCredentialsTest do
  @moduledoc """
  The client-credentials grant: what is sent, what is read back, and what a
  refusal looks like.

  The requests are stubbed with `Req.Test`, so what is asserted is the form the
  provider actually receives — the grant this module exists to speak.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Auth.ClientCredentials

  @token_url "https://id.example.com/oauth2/token"

  defp settings(overrides \\ %{}) do
    Map.merge(
      %{
        token_url: @token_url,
        client_id: "0f8a…",
        scope: "read:content",
        req_options: [plug: {Req.Test, __MODULE__}]
      },
      overrides
    )
  end

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)

  # No provider's name is in this module: the deployment names an issuer and the
  # endpoint comes from the document that issuer publishes.
  test "an issuer's own document names the token endpoint" do
    issuer = "https://id-#{System.unique_integer([:positive])}.example.com"

    stub(fn conn ->
      case conn.request_path do
        "/.well-known/openid-configuration" ->
          Req.Test.json(conn, %{"issuer" => issuer, "token_endpoint" => @token_url})

        _token ->
          assert conn.body_params["grant_type"] == "client_credentials"
          Req.Test.json(conn, %{"access_token" => "at-discovered", "expires_in" => 120})
      end
    end)

    assert {:ok, %{token: "at-discovered", expires_in: 120}} =
             ClientCredentials.fetch(settings(%{token_url: nil, issuer: issuer}), "s3cret")
  end

  # A provider whose document names nothing has to be given the address: reading
  # an empty answer as "use the issuer plus /token" would invent an endpoint.
  test "a document with no endpoint is an answer to act on, not a guess" do
    issuer = "https://bare-#{System.unique_integer([:positive])}.example.com"
    stub(fn conn -> Req.Test.json(conn, %{"issuer" => issuer}) end)

    assert ClientCredentials.fetch(settings(%{token_url: nil, issuer: issuer}), "s3cret") ==
             {:error, :token_endpoint_not_published}
  end

  test "the grant is sent as a form, with the secret and nothing invented" do
    stub(fn conn ->
      assert conn.method == "POST"
      assert conn.body_params["grant_type"] == "client_credentials"
      assert conn.body_params["client_id"] == "0f8a…"
      assert conn.body_params["client_secret"] == "s3cret"
      assert conn.body_params["scope"] == "read:content"

      Req.Test.json(conn, %{"access_token" => "at-1", "expires_in" => 3_599})
    end)

    assert {:ok, %{token: "at-1", expires_in: 3_599}} =
             ClientCredentials.fetch(settings(), "s3cret")
  end

  test "a provider that wants no scope is not sent an empty one" do
    stub(fn conn ->
      refute Map.has_key?(conn.body_params, "scope")
      Req.Test.json(conn, %{"access_token" => "at-2", "expires_in" => 60})
    end)

    assert {:ok, %{token: "at-2"}} = ClientCredentials.fetch(settings(%{scope: nil}), "s3cret")
  end

  test "a provider that names no lifetime is assumed to hand out an hour" do
    stub(fn conn -> Req.Test.json(conn, %{"access_token" => "at-3"}) end)

    assert {:ok, %{expires_in: 3_600}} = ClientCredentials.fetch(settings(), "s3cret")
  end

  # OAuth says the lifetime is a number; providers that publish it as a string
  # are common, so the number in the string is the lifetime.
  test "a lifetime written as text is read as the number in it" do
    stub(fn conn -> Req.Test.json(conn, %{"access_token" => "at-4", "expires_in" => "1800"}) end)

    assert {:ok, %{expires_in: 1_800}} = ClientCredentials.fetch(settings(), "s3cret")
  end

  test "a lifetime that says nothing usable is an hour" do
    stub(fn conn ->
      Req.Test.json(conn, %{"access_token" => "at-5", "expires_in" => "until revoked"})
    end)

    assert {:ok, %{expires_in: 3_600}} = ClientCredentials.fetch(settings(), "s3cret")
  end

  # A refusal that names only its error code is still the provider's words, and
  # an answer that is not a document at all is quoted rather than swallowed.
  test "a refusal with no sentence of its own keeps its code" do
    stub(fn conn ->
      conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => "invalid_grant"})
    end)

    assert {:error, {:http, 401, "invalid_grant"}} =
             ClientCredentials.fetch(settings(), "s3cret")
  end

  test "a refusal that is not a document is quoted" do
    stub(fn conn ->
      conn |> Plug.Conn.put_status(502) |> Plug.Conn.send_resp(502, "<html>Bad gateway</html>")
    end)

    assert {:error, {:http, 502, body}} = ClientCredentials.fetch(settings(), "s3cret")
    assert body =~ "Bad gateway"
  end

  test "a refusal says what the provider said, and never the secret" do
    stub(fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "error" => "invalid_client",
        "error_description" => "AADSTS7000215: Invalid client secret provided."
      })
    end)

    assert {:error, {:http, 400, body}} = ClientCredentials.fetch(settings(), "s3cret")
    assert body =~ "AADSTS7000215"
    refute body =~ "s3cret"
  end

  # An answer that puts its correlation and trace ids ahead of the sentence used
  # to lose the sentence to the length limit, so "the required field 'scope' is
  # missing" arrived as a wall of ids. The description is taken out of the answer
  # first, and it is what the log and the screen quote.
  test "the provider's sentence is kept even when its answer leads with ids" do
    stub(fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "correlation_id" => String.duplicate("c", 400),
        "error" => "invalid_request",
        "error_codes" => [90_014],
        "error_description" =>
          "AADSTS90014: The required field 'scope' is missing from the credential."
      })
    end)

    assert {:error, {:http, 400, body}} = ClientCredentials.fetch(settings(), "s3cret")
    assert body =~ "The required field 'scope' is missing"
    assert body =~ "invalid_request"

    assert ClientCredentials.describe({:http, 400, body}) =~
             "the provider answered 400: AADSTS90014"
  end

  # Every way the exchange can fail ends up on a screen, so every one of them has
  # to be a sentence. This is the table an operator reads instead of a term.
  test "every way an exchange fails is said in words" do
    answers = [
      {{:transport, %Req.TransportError{reason: :timeout}}, "could not be reached"},
      {{:no_token, "{}"}, "held no access token"},
      {{:unexpected_body, "<html>"}, "could not be read"},
      {{:discovery, 500}, "OpenID document was refused (HTTP 500)"},
      {{:discovery_transport, :econnrefused}, "OpenID document could not be read"},
      {{:discovery_body, "no"}, "OpenID document could not be read: no"},
      {:token_endpoint_not_published, "names no token endpoint"},
      {:token_url_required, "no token endpoint is configured"},
      {{:http, 401, "unauthorized"}, "the provider answered 401: unauthorized"},
      {:something_unheard_of, "something_unheard_of"}
    ]

    for {reason, expected} <- answers do
      assert ClientCredentials.describe(reason) =~ expected, inspect(reason)
    end
  end

  test "a success with no token in it is not a token either" do
    stub(fn conn -> Req.Test.json(conn, %{"token_type" => "Bearer"}) end)

    assert {:error, {:no_token, body}} = ClientCredentials.fetch(settings(), "s3cret")
    assert body =~ "Bearer"
  end

  test "an unreachable provider is a transport error, not a token" do
    stub(fn conn -> Req.Test.transport_error(conn, :timeout) end)

    assert {:error, {:transport, %Req.TransportError{reason: :timeout}}} =
             ClientCredentials.fetch(settings(), "s3cret")
  end

  test "no secret is asked of a provider at all" do
    assert {:error, :secret_required} = ClientCredentials.fetch(settings(), "")
  end

  test "no endpoint is a configuration error" do
    assert {:error, :token_url_required} =
             ClientCredentials.fetch(settings(%{token_url: nil}), "s3cret")
  end
end
