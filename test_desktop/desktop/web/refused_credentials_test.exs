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
    file = Path.join(System.tmp_dir!(), "cm-refused-#{System.unique_integer([:positive])}.json")
    File.write!(file, JSON.encode_to_iodata!(%{"site" => @site, "root" => System.tmp_dir!()}))

    previous_settings = Application.get_env(:confluence_phx_mirror, :settings_file)
    previous_store = Application.get_env(:confluence_phx_mirror, :desktop_credentials)
    Application.put_env(:confluence_phx_mirror, :settings_file, file)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)

    Health.clear()
    :ok = Credentials.put(Settings.account(@site), "JSESSIONID=stale")

    on_exit(fn ->
      Health.clear()
      Credentials.delete(Settings.account(@site))
      restore(:settings_file, previous_settings)
      restore(:desktop_credentials, previous_store)
      File.rm_rf!(file)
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
end
