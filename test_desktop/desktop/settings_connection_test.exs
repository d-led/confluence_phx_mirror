defmodule ConfluencePhxMirror.Desktop.SettingsConnectionTest do
  @moduledoc """
  What the client is told about the workspace it reads through.

  A connection is three things — an address, an account and a secret — and the
  client is only usable with all of them. This was broken in the order a person
  does it: the address arrives when the settings are applied, the token a moment
  later when the credential store answers, and that second write took the
  address away. A Data Center workspace then held a token and no address, so the
  site answered `:host_not_allowed` however good the token was — and the window
  reported it as a token that had not been saved.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Confluence.{DcHttpSource, HttpSource}
  alias ConfluencePhxMirror.Desktop.{Credentials, Settings}
  alias ConfluencePhxMirror.Desktop.Credentials.Memory

  @dc "http://localhost:8090"
  @cloud "https://acme.atlassian.net"
  @token "NzA0NTk2NDc0Njk1OnBhdA=="

  setup do
    home = Path.join(System.tmp_dir!(), "cm-connection-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous_home = Application.get_env(:confluence_phx_mirror, :workspace_home)
    previous_store = Application.get_env(:confluence_phx_mirror, :desktop_credentials)
    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)

    on_exit(fn ->
      for module <- [HttpSource, DcHttpSource],
          do: Application.put_env(:confluence_phx_mirror, module, [])

      Credentials.delete(Settings.account(@dc))
      Credentials.delete(Settings.account(@cloud))
      Credentials.delete(Settings.oauth_account(@dc))
      Credentials.delete(Settings.oauth_account(@cloud))
      restore(:workspace_home, previous_home)
      restore(:desktop_credentials, previous_store)
      File.rm_rf!(home)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  # The workspace's own record, which is what the client's configuration is
  # derived from. Written directly: this is about applying it, not about the
  # screen that saves it.
  # "I switched to JSESSIONID and it complained about a token": the save asked
  # for the secret of the mode it was leaving, and refused for the secret the
  # form had just promised was stored. The refusal names the kind it wanted.
  test "switching to a browser session needs that session's cookie, not the client secret" do
    record(@dc, "data_center", %{"auth" => %{"mode" => "client_credentials"}})
    :ok = Credentials.put(Settings.oauth_account(@dc), "the-client-secret")

    attrs = %{site: @dc, edition: "data_center", auth_mode: "cookie", secret: ""}

    assert Settings.configure(attrs) == {:error, {:secret_required, :session_cookie}}
  end

  test "the secret stored for one way of signing in is not another's" do
    record(@dc, "data_center", %{"auth" => %{"mode" => "client_credentials"}})
    :ok = Credentials.put(Settings.oauth_account(@dc), "the-client-secret")

    assert Settings.secret("client_credentials") == {:ok, "the-client-secret"}
    assert Settings.secret("cookie") == {:error, :not_found}
  end

  defp record(site, edition, extra \\ %{}) do
    settings =
      Map.merge(%{"site" => site, "edition" => edition, "auth" => %{"mode" => "token"}}, extra)

    File.mkdir_p!(Settings.root())
    File.write!(Settings.file(), JSON.encode_to_iodata!(settings))
  end

  defp config(module), do: Application.get_env(:confluence_phx_mirror, module, [])

  test "a Data Center workspace keeps its address when the token is applied" do
    record(@dc, "data_center")
    :ok = Credentials.put(Settings.account(@dc), @token)

    Settings.apply_credentials()

    assert config(DcHttpSource)[:base_url] == @dc
    assert config(DcHttpSource)[:api_token] == @token
  end

  test "a Data Center workspace is told no account, because its token has none" do
    record(@dc, "data_center", %{"email" => "someone@example.com"})
    :ok = Credentials.put(Settings.account(@dc), @token)

    Settings.apply_credentials()

    refute Keyword.has_key?(config(DcHttpSource), :email)
  end

  test "the pace is part of the connection, and one second is what a second means" do
    record(@dc, "data_center", %{"rate" => %{"requests" => 2, "per" => "second"}})

    assert Settings.rate() == %{requests: 2, per: "second"}
    assert Settings.pace() == {2.0, 2}
  end

  test "a pace said over a minute trickles rather than spending the minute at once" do
    record(@dc, "data_center", %{"rate" => %{"requests" => 60, "per" => "minute"}})

    # One a second, and a burst of one: a minute is not a licence to send sixty.
    assert Settings.pace() == {1.0, 1}
  end

  test "a workspace that never said a pace reads politely" do
    record(@dc, "data_center")

    assert Settings.rate() == %{requests: 2, per: "second"}
  end

  test "a pace that is a typo is the default, not an unbounded read" do
    for rate <- [
          %{"requests" => 0, "per" => "second"},
          %{"requests" => "lots", "per" => "second"},
          %{"requests" => 2, "per" => "fortnight"}
        ] do
      record(@dc, "data_center", %{"rate" => rate})
      assert Settings.rate() == %{requests: 2, per: "second"}, inspect(rate)
    end
  end

  test "a Cloud workspace keeps its address and its account beside the token" do
    record(@cloud, "cloud", %{"email" => "someone@example.com"})
    :ok = Credentials.put(Settings.account(@cloud), @token)

    Settings.apply_credentials()

    assert config(HttpSource)[:base_url] == @cloud
    assert config(HttpSource)[:email] == "someone@example.com"
    assert config(HttpSource)[:api_token] == @token
  end

  test "a workspace whose secret is gone is left without a token, not with an old one" do
    record(@dc, "data_center")

    Application.put_env(:confluence_phx_mirror, DcHttpSource,
      api_token: "a-token-from-another-workspace"
    )

    Settings.apply_credentials()

    assert config(DcHttpSource)[:base_url] == @dc
    refute Keyword.has_key?(config(DcHttpSource), :api_token)
  end

  # One workspace mirrors one site, so exactly one client is given an address.
  # The other one used to keep whatever the operator's shell had seeded there,
  # and the shared parser read *that* module's base URL: a Data Center mirror of
  # `localhost:8090` stored `https://dled.atlassian.net/wiki/spaces/…` for every
  # page, however often it was re-read. Both halves are pinned here and in
  # `DcHttpSourceTest` — the parser takes its site from the caller.
  test "a workspace configures one site, and the other edition keeps none" do
    Application.put_env(:confluence_phx_mirror, HttpSource,
      base_url: "https://from-the-shell.atlassian.net",
      page_size: 25
    )

    record(@dc, "data_center")
    :ok = Credentials.put(Settings.account(@dc), @token)

    Settings.apply_credentials()

    assert config(DcHttpSource)[:base_url] == @dc
    refute Keyword.has_key?(config(HttpSource), :base_url)
    # What is not a connection stays: the address is the workspace's to state.
    assert config(HttpSource)[:page_size] == 25
  end

  # A client secret is filed under the site's *application* account, and "is a
  # secret stored?" and "is this workspace ready?" are questions about the
  # secret this workspace actually signs in with. Asked of the personal-token
  # account, a saved client secret read as none — so the tool called a
  # configured workspace unconfigured and served the setup form again, which is
  # what "I enter the client secret and Save and continue does nothing" is.
  test "a saved client secret is the secret this workspace reports" do
    record(@dc, "data_center", %{
      "auth" => %{
        "mode" => "client_credentials",
        "issuer" => "https://id.example.com",
        "token_url" => "http://localhost:8090/rest/oauth2/latest/token",
        "client_id" => "an-application"
      }
    })

    :ok = Credentials.put(Settings.oauth_account(@dc), "the-client-secret")

    assert Settings.secret() == {:ok, "the-client-secret"}
    assert Settings.readiness() == :ready
    assert Settings.configured?()

    # The issuer is kept beside the rest of the application's configuration: it
    # is what the token endpoint is discovered from.
    assert Settings.client_settings().issuer == "https://id.example.com"
    assert Settings.client_settings().client_id == "an-application"
  end
end
