defmodule ConfluencePhxMirror.Desktop.Web.RefusedCredentialsTest do
  @moduledoc """
  What the home screen says when the site refuses the credentials it was given.

  A configured workspace is not the same thing as a working one, and the screen
  that says "Ready" must not keep saying it after the site has said no. The
  refusal is quoted, and the press that repairs it is on the same line.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop.{Credentials, Health, Settings}
  alias ConfluencePhxMirror.Desktop.Credentials.Memory
  alias ConfluencePhxMirror.Desktop.Web.Page

  @site "http://localhost:8090"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-refused-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "settings.json"), JSON.encode_to_iodata!(%{"site" => @site}))

    previous_home = Application.get_env(:confluence_phx_mirror, :workspace_home)
    previous_store = Application.get_env(:confluence_phx_mirror, :desktop_credentials)
    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)

    Health.clear()
    :ok = Credentials.put(Settings.account(@site), "JSESSIONID=stale")

    on_exit(fn ->
      Health.clear()
      Credentials.delete(Settings.account(@site))
      restore(:workspace_home, previous_home)
      restore(:desktop_credentials, previous_store)
      File.rm_rf!(home)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  test "a workspace the site answered says nothing about credentials" do
    assert Settings.readiness() == :ready
    refute Page.home() =~ "credentials-refused"
  end

  test "a refused workspace is told in the site's own words, and where to fix it" do
    :ok = Health.auth_refused({:unauthorized, "Session expired, log in again"})

    page = Page.home()

    assert page =~ ~s(id="credentials-refused")
    assert page =~ "HTTP 401"
    assert page =~ "Session expired, log in again"
    assert page =~ ~s(href="/__tool/setup")
  end

  test "a refusal that came with no explanation still names the status and the repair" do
    :ok = Health.auth_refused({:forbidden, ""})

    page = Page.home()

    assert page =~ "HTTP 403"
    assert page =~ ~s(href="/__tool/setup")
  end

  # A workspace signing in as an application was "Ready" while every read
  # failed, and the provider's sentence — the one that named the missing scope —
  # was only in the log. The screen quotes it now.
  test "a token the provider refused to issue is quoted, with where to repair it" do
    :ok =
      Health.provider_refused(
        {:http, 400, "AADSTS90014: The required field scope is missing from the credential"}
      )

    page = Page.home()

    assert page =~ ~s(id="token-not-fetched")
    assert page =~ "the provider answered 400"
    assert page =~ "The required field scope is missing"
    assert page =~ ~s(href="/__tool/setup")
  end

  test "a workspace whose token arrived says nothing about the provider" do
    :ok = Health.provider_answered()

    refute Page.home() =~ "token-not-fetched"
  end
end
