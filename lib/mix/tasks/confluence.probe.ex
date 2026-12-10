defmodule Mix.Tasks.Confluence.Probe do
  @shortdoc "Checks Confluence base URL and credentials"

  @moduledoc """
  Asks the site who this mirror is signed in as, and prints the account. Use it
  before a first real sync:

      CM_SOURCE=http CM_CONFLUENCE_SITE=https://acme.atlassian.net \\
      CM_ATL_EMAIL=you@acme.com CM_ATL_TOKEN=… mix confluence.probe

      CM_SOURCE=http CM_CONFLUENCE_EDITION=data_center \\
      CM_CONFLUENCE_SITE=http://wiki.acme.internal CM_DC_COOKIE="JSESSIONID=…" \\
      mix confluence.probe

  A `403 caller cannot access Confluence` means the API token's account has no
  Confluence product access on that site; a `401` means the e-mail/token pair is
  wrong. On a Data Center install it means the session cookie has expired, and
  the answer says which credential the client presented.
  """

  use Mix.Task

  alias ConfluencePhxMirror.Confluence.{DcHttpSource, HttpSource, Source}

  @impl true
  def run(_args) do
    Mix.Task.run("app.start")
    source = Source.source()

    cond do
      source == DcHttpSource -> probe_data_center()
      source == HttpSource -> probe_cloud()
      true -> no_credentials(source)
    end
  end

  defp no_credentials(source) do
    Mix.shell().info("""
    The configured source is #{inspect(source)}, so there are no Confluence
    credentials to probe. Re-run with CM_SOURCE=http.
    """)

    exit({:shutdown, 2})
  end

  defp probe_cloud do
    case HttpSource.probe() do
      {:ok, info} ->
        Mix.shell().info("""
        Connected to #{info.base_url}
        Account: #{info.display_name} <#{info.email}> (#{info.account_id})
        """)

      {:error, :missing_base_url} ->
        Mix.raise("CM_CONFLUENCE_SITE is not set.")

      {:error, {:unauthorized, body}} ->
        Mix.shell().error("Confluence rejected the credentials (HTTP 401).")
        Mix.shell().error("Check CM_ATL_EMAIL and CM_ATL_TOKEN. Confluence said: #{body}")
        exit({:shutdown, 1})

      {:error, {:forbidden, body}} ->
        Mix.shell().error("Confluence refused the call (HTTP 403) for the configured account.")
        Mix.shell().error("Confluence said: #{body}")
        Mix.shell().error(access_hint())
        exit({:shutdown, 1})

      {:error, reason} ->
        Mix.raise("Probe failed: #{inspect(reason)}")
    end
  end

  # The Data Center answer is about the doors this client has: a token the
  # install does not take and a session that expired both answer 401, so the
  # sentence names the door *and* what to do about that one.
  defp probe_data_center do
    door = DcHttpSource.credential_door()

    case DcHttpSource.probe() do
      {:ok, info} ->
        Mix.shell().info("""
        Connected to #{info.base_url}
        Account: #{info.display_name || "unknown"} <#{info.email || "unknown"}> (#{info.account_id})
        Signed in with #{door}
        """)

      {:error, {:unauthorized, body}} ->
        Mix.shell().error(
          "Confluence rejected the credential (HTTP 401), signed in with #{door}."
        )

        Mix.shell().error(json_reason(body))
        Mix.shell().error(data_center_hint(door))
        exit({:shutdown, 1})

      {:error, {:forbidden, body}} ->
        Mix.shell().error("Confluence refused the call (HTTP 403), signed in with #{door}.")
        Mix.shell().error(json_reason(body))
        exit({:shutdown, 1})

      {:error, reason} ->
        Mix.raise("Probe failed: #{inspect(reason)}")
    end
  end

  defp data_center_hint("a session cookie") do
    """

    A JSESSIONID belongs to one browser session and dies with it. Sign in to the
    site again and paste the cookie over: either `JSESSIONID=…` or the value the
    browser's cookie table shows.
    """
  end

  defp data_center_hint("a personal access token") do
    """

    A Data Center token is created by the account itself (Profile → Personal
    Access Tokens) and needs no Cloud token in its place: check CM_DC_TOKEN.
    """
  end

  defp data_center_hint(_basic_or_nothing) do
    """

    Check CM_DC_USERNAME and CM_DC_PASSWORD — Basic auth has to be enabled on the
    install — or set CM_DC_COOKIE to a signed-in session.
    """
  end

  # The site's own words, without the XML or JSON wrapper around them: a DC 401
  # arrives as `<status><message>…</message></status>`, and the message is the
  # part a person can act on. A container-level 401 is an HTML page, whose title
  # is the only part worth printing.
  defp json_reason(body) when is_binary(body) do
    case Regex.run(~r{<message>(.*?)</message>}s, body) ||
           Regex.run(~r{"message"\s*:\s*"([^"]+)"}, body) ||
           Regex.run(~r{<title>(.*?)</title>}s, body) do
      [_, message] -> "Confluence said: #{message}"
      _ -> "Confluence said: #{String.slice(body, 0, 160)}"
    end
  end

  defp json_reason(body), do: "Confluence said: #{inspect(body)}"

  # A 403 from Confluence means the caller reached the site but was refused by
  # it; there are only three ways to get there, so name all three.
  defp access_hint do
    """

    Confluence knows the site but refuses this caller. Check, in this order:

      1. the account can open #{site_url()}/wiki in a browser at all;
      2. the token belongs to that same account (id.atlassian.com -> Security ->
         API tokens lists them per account);
      3. the account holds a Confluence seat on that site, and the
         organisation allows API tokens for Confluence
         (admin.atlassian.com -> Policies).

    An e-mail that does not exist on the site is refused exactly like one
    without a Confluence seat, so a wrong CM_ATL_EMAIL looks identical.
    """
  end

  defp site_url do
    :confluence_phx_mirror
    |> Application.get_env(HttpSource, [])
    |> Keyword.get(:base_url, "https://<site>.atlassian.net")
  end
end
