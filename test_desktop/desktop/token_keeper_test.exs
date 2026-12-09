defmodule ConfluencePhxMirror.Desktop.TokenKeeperTest do
  @moduledoc """
  What an application's workspace does when the provider will not issue a token.

  The keeper used to say it in the log and nowhere else: the screen showed
  "Ready" over a workspace whose every read failed, and the sentence that named
  the repair — a missing scope, a wrong client id — was in a file the person
  running the tool does not read. Both read the same sentence now.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop.{Credentials, Health, Settings, TokenKeeper}
  alias ConfluencePhxMirror.Desktop.Credentials.Memory

  @site "https://acme.atlassian.net"
  @token_url "https://id.example.com/oauth2/token"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-keeper-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous_home = Application.get_env(:confluence_phx_mirror, :workspace_home)
    previous_store = Application.get_env(:confluence_phx_mirror, :desktop_credentials)
    previous_req = Application.get_env(:confluence_phx_mirror, :auth_req_options)

    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)
    Application.put_env(:confluence_phx_mirror, :auth_req_options, plug: {Req.Test, __MODULE__})

    File.mkdir_p!(Settings.root())

    File.write!(
      Settings.file(),
      JSON.encode_to_iodata!(%{
        "site" => @site,
        "auth" => %{
          "mode" => "client_credentials",
          "token_url" => @token_url,
          "client_id" => "an-application"
        }
      })
    )

    :ok = Credentials.put(Settings.oauth_account(@site), "the-client-secret")
    Health.clear()

    on_exit(fn ->
      Health.clear()
      Credentials.delete(Settings.oauth_account(@site))
      restore(:workspace_home, previous_home)
      restore(:desktop_credentials, previous_store)
      restore(:auth_req_options, previous_req)
      File.rm_rf!(home)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)

  defp answering(status, body) do
    stub(fn conn -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body) end)
  end

  # The keeper casts to itself on `refresh/0`, so one message round trip is what
  # "it has looked again" means.
  defp looked_again(keeper) do
    TokenKeeper.refresh()
    _ = :sys.get_state(keeper)
  end

  test "a provider's refusal is kept in the provider's own words" do
    answering(400, %{
      "error" => "invalid_request",
      "error_description" => "AADSTS90014: The required field 'scope' is missing"
    })

    {:ok, keeper} = start_supervised(TokenKeeper)
    _ = :sys.get_state(keeper)

    assert {:http, 400, detail} = Health.provider_refused_status()
    assert detail =~ "The required field 'scope' is missing"
    assert detail =~ "invalid_request"
  end

  test "a token that arrives afterwards clears the refusal" do
    answering(400, %{"error_description" => "wrong client id"})

    {:ok, keeper} = start_supervised(TokenKeeper)
    _ = :sys.get_state(keeper)
    assert Health.provider_refused_status() != nil

    stub(fn conn -> Req.Test.json(conn, %{"access_token" => "at", "expires_in" => 3600}) end)
    looked_again(keeper)

    assert Health.provider_refused_status() == nil
  end

  test "a workspace that signs in with a token is not an exchange at all" do
    File.write!(Settings.file(), JSON.encode_to_iodata!(%{"site" => @site}))
    :ok = Credentials.put(Settings.account(@site), "a-personal-token")

    {:ok, keeper} = start_supervised(TokenKeeper)
    _ = :sys.get_state(keeper)

    assert Health.provider_refused_status() == nil
  end
end
