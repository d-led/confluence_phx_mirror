defmodule ConfluencePhxMirror.Auth.ClientCredentials do
  @moduledoc """
  A token fetched with an application's own credentials, and kept until it
  expires.

  The desktop tool signs in as an *application* rather than as a person: a
  tenant, a client id and a client secret, exchanged at the provider's token
  endpoint for an access token with a lifetime. Nothing human is involved, so the
  token is fetched when it is needed and replaced before it stops working —
  `ConfluencePhxMirror.Desktop.TokenKeeper` is what does the replacing.

  Every provider that speaks the OAuth2 [client credentials
  grant](https://datatracker.ietf.org/doc/html/rfc6749#section-4.4) takes the same
  form-encoded request, so a deployment names its provider and that is the whole
  of the configuration: an **issuer** whose OpenID document publishes the token
  endpoint (`ConfluencePhxMirror.Auth.Discovery`), or the endpoint itself for a
  provider that publishes none. Nothing here knows any provider's name.

  A provider that cannot do this grant has to be told apart from one that can:
  GitHub's *OAuth Apps* have no client-credentials flow at all — a GitHub *App*
  signs a JWT with its private key and exchanges that for an installation token,
  which is a different shape of credential and not something a client id and a
  secret can stand in for.
  """

  alias ConfluencePhxMirror.Auth.Discovery

  @default_timeout 15_000

  @typedoc "What the token endpoint is told, and how to reach it."
  @type settings :: %{
          optional(:token_url) => String.t() | nil,
          optional(:issuer) => String.t() | nil,
          required(:client_id) => String.t(),
          optional(:scope) => String.t() | nil,
          optional(:req_options) => keyword(),
          optional(:timeout) => pos_integer()
        }

  @typedoc "A token and when it stops working, in seconds from now."
  @type token :: %{token: String.t(), expires_in: pos_integer()}

  @doc """
  Asks the provider for a token.

  `expires_in` defaults to an hour when the provider does not say — every
  provider that omits it hands out long-lived tokens, and a shorter guess would
  mean asking needlessly.
  """
  @spec fetch(settings(), String.t()) :: {:ok, token()} | {:error, term()}
  def fetch(settings, secret) when is_binary(secret) and secret != "" do
    with {:ok, url} <- token_url(settings) do
      request =
        [
          method: :post,
          url: url,
          form: form(settings, secret),
          receive_timeout: Map.get(settings, :timeout, @default_timeout),
          retry: false
        ] ++ Map.get(settings, :req_options, [])

      case Req.request(request) do
        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
          parse(body)

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:http, status, snippet(body)}}

        {:error, reason} ->
          {:error, {:transport, reason}}
      end
    end
  end

  def fetch(_settings, _no_secret), do: {:error, :secret_required}

  # Where the token comes from: the address when the deployment named one, else
  # the provider's own published answer. Discovery shares the deployment's `Req`
  # options, which is how a test hands in its transport for both calls.
  defp token_url(settings) do
    case Map.get(settings, :token_url) do
      url when is_binary(url) and url != "" ->
        {:ok, url}

      _not_named ->
        case Map.get(settings, :issuer) do
          issuer when is_binary(issuer) and issuer != "" ->
            Discovery.token_endpoint(issuer, Map.get(settings, :req_options, []))

          _no_issuer ->
            {:error, :token_url_required}
        end
    end
  end

  # The grant as RFC 6749 §4.4 defines it. `scope` is optional there and required
  # by some providers, so it is sent only when it was configured — an empty one
  # is a refusal at some endpoints, not "any scope".
  defp form(settings, secret) do
    [
      {"grant_type", "client_credentials"},
      {"client_id", Map.fetch!(settings, :client_id)},
      {"client_secret", secret}
    ] ++ scope(Map.get(settings, :scope))
  end

  defp scope(nil), do: []
  defp scope(""), do: []
  defp scope(value) when is_binary(value), do: [{"scope", value}]

  defp parse(body) when is_map(body) do
    case body do
      %{"access_token" => token} when is_binary(token) and token != "" ->
        {:ok, %{token: token, expires_in: expires_in(body["expires_in"])}}

      _no_token ->
        {:error, {:no_token, snippet(body)}}
    end
  end

  defp parse(body), do: {:error, {:unexpected_body, snippet(body)}}

  defp expires_in(seconds) when is_integer(seconds) and seconds > 0, do: seconds

  defp expires_in(seconds) when is_binary(seconds) do
    case Integer.parse(seconds) do
      {value, _rest} when value > 0 -> value
      _not_a_number -> 3_600
    end
  end

  defp expires_in(_absent), do: 3_600

  # A provider's error body names the tenant or the grant that was refused, which
  # is what an operator needs to see; it never contains the secret.
  defp snippet(body) when is_binary(body), do: String.slice(body, 0, 300)

  defp snippet(%{} = body),
    do: body |> JSON.encode_to_iodata!() |> IO.iodata_to_binary() |> snippet()

  defp snippet(_none), do: ""
end
