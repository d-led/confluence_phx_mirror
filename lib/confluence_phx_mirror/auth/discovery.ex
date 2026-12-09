defmodule ConfluencePhxMirror.Auth.Discovery do
  @moduledoc """
  Where a provider says its tokens come from.

  An OpenID Connect provider publishes a document at
  `<issuer>/.well-known/openid-configuration` that names its `token_endpoint`, so
  a deployment says *who* issues the tokens and the address follows — Entra ID,
  Google, Keycloak, Okta and anything else that speaks the same standard. That
  is the whole of what this module does: one GET, validated, remembered.

  Remembered because the answer changes when a deployment is moved, not between
  two tokens, and a fetch in front of every token is a second round trip on the
  one path that has to be quick. The cache is a table of the node's own (there is
  nothing to share between nodes here) with a lifetime, so a changed endpoint is
  picked up the same day without anybody restarting anything.
  """

  @table :confluence_phx_mirror_discovery
  @path "/.well-known/openid-configuration"
  @ttl_seconds 6 * 60 * 60

  @typedoc "What the provider's document says that we use."
  @type document :: %{token_endpoint: String.t()}

  @doc """
  The token endpoint `issuer` publishes.

  `opts` is passed to `Req` unchanged, which is how a test hands in its own
  transport. A document without a usable `token_endpoint` is an error rather
  than a guess: a provider that publishes nothing has to be given the address.
  """
  @spec token_endpoint(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def token_endpoint(issuer, opts \\ []) when is_binary(issuer) do
    issuer = String.trim_trailing(String.trim(issuer), "/")

    case remembered(issuer) do
      {:ok, url} -> {:ok, url}
      :miss -> fetch(issuer, opts)
    end
  end

  @doc """
  Asks the provider again, instead of answering from memory.

  What an operator means by "it still says the old endpoint": the cache is a
  convenience, and there has to be a way past it that is not a restart.
  """
  @spec rediscover(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def rediscover(issuer, opts \\ []) when is_binary(issuer) do
    fetch(String.trim_trailing(String.trim(issuer), "/"), opts)
  end

  @doc "Forgets what was remembered about `issuer`."
  @spec forget(String.t()) :: :ok
  def forget(issuer) do
    if table_exists?(), do: :ets.delete(@table, String.trim_trailing(issuer, "/"))
    :ok
  end

  defp fetch(issuer, opts) do
    url = issuer <> @path

    case Req.request([method: :get, url: url, retry: false, receive_timeout: 15_000] ++ opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        document(body, issuer)

      {:ok, %Req.Response{status: status}} ->
        {:error, {:discovery, status}}

      {:error, reason} ->
        {:error, {:discovery_transport, reason}}
    end
  end

  defp document(body, issuer) when is_map(body) do
    case body["token_endpoint"] do
      url when is_binary(url) and url != "" ->
        remember(issuer, url)
        {:ok, url}

      _no_endpoint ->
        {:error, :token_endpoint_not_published}
    end
  end

  # A document that is not JSON is a provider that answered something else — a
  # login page, a proxy's error — and saying so beats "no token endpoint".
  defp document(body, _issuer), do: {:error, {:discovery_body, snippet(body)}}

  defp remember(issuer, url) do
    table = ensure_table()
    expires_at = System.monotonic_time(:second) + @ttl_seconds
    :ets.insert(table, {issuer, url, expires_at})
    :ok
  end

  defp remembered(issuer) do
    with true <- table_exists?(),
         [{^issuer, url, expires_at}] <- :ets.lookup(@table, issuer),
         true <- expires_at > System.monotonic_time(:second) do
      {:ok, url}
    else
      _missing_or_stale -> :miss
    end
  end

  # The table is created by whoever asks first: this module has no process of its
  # own, and a lookup is a read that must not be the thing that starts one.
  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
        @table

      table ->
        table
    end
  rescue
    # Two callers raced to create it; the other one won, and the table is there.
    ArgumentError -> @table
  end

  defp table_exists?, do: :ets.whereis(@table) != :undefined

  defp snippet(body) when is_binary(body), do: String.slice(body, 0, 200)
  defp snippet(body), do: inspect(body, limit: 20, printable_limit: 200)
end
