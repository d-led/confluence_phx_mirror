defmodule ConfluencePhxMirror.Desktop.Web.ConnectionTestButtonTest do
  @moduledoc """
  *Test connection*, the press beside *Save and continue*.

  A token that was revoked, an address that is not a Confluence, an application
  whose provider refuses: each is one answer, and the form asks for it before it
  stores anything. These tests pin what the answer is made of — the site's own
  words for who the credential is, and the refusal named as a refusal when there
  is one — and that the fields a person typed are what reaches the site.
  """

  use ExUnit.Case, async: false

  import Plug.Test

  alias ConfluencePhxMirror.Confluence.HttpSource
  alias ConfluencePhxMirror.Desktop.Credentials.Memory
  alias ConfluencePhxMirror.Desktop.Web.{Page, Tool}
  alias ConfluencePhxMirror.Desktop.{Credentials, Settings}

  @site "https://acme.atlassian.net"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-test-button-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous = %{
      home: Application.get_env(:confluence_phx_mirror, :workspace_home),
      store: Application.get_env(:confluence_phx_mirror, :desktop_credentials),
      client: Application.get_env(:confluence_phx_mirror, HttpSource)
    }

    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)
    # The client's own transport is the stub: what the form asks is what the
    # client would send, one call of it.
    Application.put_env(:confluence_phx_mirror, HttpSource,
      base_url: @site,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    Credentials.delete(Settings.account(@site))

    on_exit(fn ->
      Credentials.delete(Settings.account(@site))
      restore(:workspace_home, previous.home)
      restore(:desktop_credentials, previous.store)
      restore(HttpSource, previous.client)
      File.rm_rf!(home)
    end)

    File.mkdir_p!(Settings.root())
    File.write!(Settings.file(), JSON.encode_to_iodata!(%{"site" => @site}))
    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  defp ask(params) do
    "POST"
    |> conn("/__tool/setup/test", URI.encode_query(params))
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    |> Tool.call([])
  end

  defp answer(conn) do
    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "content-type") |> hd() =~ "application/json"
    JSON.decode!(conn.resp_body)
  end

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)

  defp who_am_i, do: stub(&Req.Test.json(&1, %{"displayName" => "Jane Doe"}))

  test "the answer names who the site says these fields sign in as" do
    who_am_i()

    assert %{"ok" => true, "detail" => detail} =
             ask(
               site: @site,
               edition: "cloud",
               auth_mode: "token",
               email: "jane@acme.com",
               secret: "a-token"
             )
             |> answer()

    assert detail == "Signed in as Jane Doe."
  end

  # The token and the account in the form are the ones on the wire: a test that
  # passed them from somewhere else would say a connection works that does not.
  test "the credential tested is the one typed into the form" do
    stub(fn conn ->
      [<<"Basic ", encoded::binary>>] = Plug.Conn.get_req_header(conn, "authorization")
      assert Base.decode64!(encoded) == "jane@acme.com:a-token"
      assert conn.request_path == "/wiki/rest/api/user/current"
      Req.Test.json(conn, %{"displayName" => "Jane Doe"})
    end)

    assert %{"ok" => true} =
             ask(
               site: @site,
               edition: "cloud",
               auth_mode: "token",
               email: "jane@acme.com",
               secret: "a-token"
             )
             |> answer()
  end

  test "a blank field tests the token already stored for this site" do
    :ok = Credentials.put(Settings.account(@site), "the-stored-token")

    stub(fn conn ->
      [<<"Basic ", encoded::binary>>] = Plug.Conn.get_req_header(conn, "authorization")
      assert Base.decode64!(encoded) == "jane@acme.com:the-stored-token"
      Req.Test.json(conn, %{"displayName" => "Jane Doe"})
    end)

    assert %{"ok" => true} =
             ask(site: @site, edition: "cloud", auth_mode: "token", email: "jane@acme.com")
             |> answer()
  end

  test "a refused credential is named as one, in the site's words" do
    stub(fn conn ->
      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{"message" => "Client must be authenticated to access this resource"})
    end)

    assert %{"ok" => false, "detail" => detail} =
             ask(
               site: @site,
               edition: "cloud",
               auth_mode: "token",
               email: "jane@acme.com",
               secret: "a-token-that-was-revoked"
             )
             |> answer()

    assert detail =~ "401"
    assert detail =~ "Client must be authenticated"
  end

  test "an application whose provider refuses says what the provider said" do
    previous = Application.get_env(:confluence_phx_mirror, :auth_req_options)
    Application.put_env(:confluence_phx_mirror, :auth_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> restore(:auth_req_options, previous) end)

    stub(fn conn ->
      conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "invalid_client"})
    end)

    assert %{"ok" => false, "detail" => detail} =
             ask(
               site: @site,
               edition: "cloud",
               auth_mode: "client_credentials",
               issuer: "https://id.acme.com",
               client_id: "an-app",
               secret: "a-secret"
             )
             |> answer()

    assert detail =~ "400"
  end

  test "the form offers the press beside the save" do
    html = Page.setup(%{})

    assert html =~ ~s(id="test-connection")
    assert html =~ "Test connection"
  end
end
