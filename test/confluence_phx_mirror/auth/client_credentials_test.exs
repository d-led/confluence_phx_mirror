defmodule ConfluencePhxMirror.Auth.ClientCredentialsTest do
  @moduledoc """
  The client-credentials grant: what is sent, what is read back, and what a
  refusal looks like.

  The requests are stubbed with `Req.Test`, so what is asserted is the form the
  provider actually receives — the grant this module exists to speak.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Auth.ClientCredentials

  @token_url "https://login.microsoftonline.com/contoso.onmicrosoft.com/oauth2/v2.0/token"

  defp settings(overrides \\ %{}) do
    Map.merge(
      %{
        token_url: @token_url,
        client_id: "0f8a…",
        scope: "0f8a…/.default",
        req_options: [plug: {Req.Test, __MODULE__}]
      },
      overrides
    )
  end

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)

  test "an Entra tenant's endpoint and scope are derived from the tenant and the client" do
    assert ClientCredentials.entra_token_url("contoso.onmicrosoft.com") == @token_url
    assert ClientCredentials.entra_scope("0f8a…") == "0f8a…/.default"
  end

  test "the grant is sent as a form, with the secret and nothing invented" do
    stub(fn conn ->
      assert conn.method == "POST"
      assert conn.body_params["grant_type"] == "client_credentials"
      assert conn.body_params["client_id"] == "0f8a…"
      assert conn.body_params["client_secret"] == "s3cret"
      assert conn.body_params["scope"] == "0f8a…/.default"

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
