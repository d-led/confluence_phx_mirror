defmodule ConfluencePhxMirror.Desktop.Health do
  @moduledoc """
  What the site said the last time this tool asked it.

  A workspace can be *configured* and still be unusable: a personal token that
  was revoked, a `JSESSIONID` whose session ended, an application secret that was
  rotated in the provider and not here. `Settings.readiness/0` answers "is
  anything missing", which is a different question — everything is present, and
  the site refuses it.

  So the last refusal is remembered, and the screens name the fix. The record is
  the site's own words (`401` with the body it gave), not a verdict invented
  here, and it is cleared the moment new credentials are stored — a person who
  did the repair should not be told again.

  Deliberately not persisted: a refusal belongs to this run. Restarting the tool
  re-asks the site, and a stale warning about yesterday's token would be worse
  than none.
  """

  @key {__MODULE__, :refused}
  @provider_key {__MODULE__, :provider_refused}

  @typedoc "The site's refusal: what it answered and what it said."
  @type refusal :: %{status: 401 | 403, detail: String.t() | nil}

  @doc """
  Records that the site refused this workspace's credentials.

  Called where the failure is already known — a space listing or a sync that came
  back unauthorised — so the home screen can say what happened instead of showing
  "Ready" over a workspace that fails at every press.
  """
  @spec auth_refused(refusal() | term()) :: :ok
  def auth_refused(refusal), do: :persistent_term.put(@key, normalize(refusal))

  @doc "The last refusal, or `nil` when the site last answered."
  @spec auth_refused_status() :: refusal() | nil
  def auth_refused_status, do: :persistent_term.get(@key, nil)

  @doc """
  Records that the provider would not give the tool a token.

  A different question from the site refusing one: in client-credentials mode
  the token never leaves the provider, so the site is not asked at all. A
  workspace in that state looks configured and every read fails, and the reason
  — a missing scope, a wrong client id — is in the provider's answer. It is kept
  here, in the provider's words, for the screen to quote.
  """
  @spec provider_refused(term()) :: :ok
  def provider_refused(reason), do: :persistent_term.put(@provider_key, reason)

  @doc "Why the last token exchange failed, or `nil` when one succeeded."
  @spec provider_refused_status() :: term() | nil
  def provider_refused_status, do: :persistent_term.get(@provider_key, nil)

  @doc "Forgets a failed exchange: a later one succeeded."
  @spec provider_answered() :: :ok
  def provider_answered, do: erase(@provider_key)

  defp erase(key) do
    case :persistent_term.get(key, nil) do
      nil -> :ok
      _value -> :persistent_term.erase(key)
    end

    :ok
  end

  @doc "Forgets the refusal: the credentials were replaced, or the site answered."
  @spec clear() :: :ok
  def clear do
    erase(@key)
    erase(@provider_key)
  end

  @doc """
  Whether this error is the site refusing the *credentials*, rather than being
  unreachable or unhappy about the request.

  Only a `401` or a `403` is a repair somebody can do in the connection form; a
  timeout is not, and a `404` is an address.
  """
  @spec refusal?(term()) :: boolean()
  def refusal?({:unauthorized, _detail}), do: true
  def refusal?({:forbidden, _detail}), do: true
  def refusal?(_other), do: false

  defp normalize({:unauthorized, detail}), do: %{status: 401, detail: text(detail)}
  defp normalize({:forbidden, detail}), do: %{status: 403, detail: text(detail)}
  defp normalize(_other), do: %{status: 401, detail: nil}

  defp text(detail) when is_binary(detail) and detail != "", do: detail
  defp text(_none), do: nil
end
