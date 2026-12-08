defmodule ConfluencePhxMirror.Desktop.SettingsAuthTest do
  @moduledoc """
  How the desktop workspace signs in, and where its secret is filed.

  The library is redirected to a temporary folder: these cases are about a
  recorded workspace, and a test that wrote the real one would be a test about
  somebody's machine.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop.Settings

  setup do
    home = Path.join(System.tmp_dir!(), "cm-auth-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous = Application.get_env(:confluence_phx_mirror, :workspace_home)
    Application.put_env(:confluence_phx_mirror, :workspace_home, home)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:confluence_phx_mirror, :workspace_home, previous),
        else: Application.delete_env(:confluence_phx_mirror, :workspace_home)

      File.rm_rf!(home)
    end)

    # The workspace's own record, which is what a folder says about itself.
    %{settings: Path.join(home, "settings.json")}
  end

  defp record(file, recorded), do: File.write!(file, JSON.encode_to_iodata!(recorded))

  test "a workspace recorded before there was a choice signs in with a token", %{settings: file} do
    record(file, %{"site" => "https://acme.atlassian.net"})

    assert Settings.auth_mode() == "token"
    refute Settings.client_credentials?()
  end

  test "a workspace that names an application says so", %{settings: file} do
    record(file, %{
      "site" => "https://wiki.example.com",
      "auth" => %{
        "mode" => "client_credentials",
        "token_url" => "https://login.microsoftonline.com/contoso/oauth2/v2.0/token",
        "client_id" => "0f8a",
        "scope" => "0f8a/.default"
      }
    })

    assert Settings.client_credentials?()

    assert %{
             token_url: "https://login.microsoftonline.com/contoso/oauth2/v2.0/token",
             client_id: "0f8a",
             scope: "0f8a/.default"
           } = Settings.client_settings()
  end

  test "a workspace that signs in through a browser session says so", %{settings: file} do
    record(file, %{"site" => "http://localhost:8090", "auth" => %{"mode" => "cookie"}})

    assert Settings.auth_mode() == "cookie"
    refute Settings.client_credentials?()
  end

  # A personal token and an application's secret for one site are two secrets.
  # Reading one as the other is how a token reaches a provider that never issued
  # it, so the accounts differ by more than the site.
  test "an application's secret is filed apart from a personal token" do
    site = "https://wiki.example.com"

    assert Settings.oauth_account(site) == Settings.account(site) <> ":oauth"
    assert Settings.oauth_account(site) != Settings.account(site)
  end

  test "with a personal token there is nothing to rotate, and no network to reach", %{settings: file} do
    record(file, %{"site" => "https://acme.atlassian.net"})

    assert {:error, :not_configured} = Settings.rotate_token()
  end
end
