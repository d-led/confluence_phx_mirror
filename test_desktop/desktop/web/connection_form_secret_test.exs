defmodule ConfluencePhxMirror.Desktop.Web.ConnectionFormSecretTest do
  @moduledoc """
  Whether the connection form says that a token is already stored.

  It does not print the token — a secret in a page is a secret in a screenshot,
  a cache and every extension with a content script — but an empty password box
  beside a stored token read as a token that had not been saved, which is a
  person re-typing a working credential and calling the tool broken. So the field
  itself says it, in a hint, and the value stays where it belongs.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop.{Credentials, Settings}
  alias ConfluencePhxMirror.Desktop.Credentials.Memory
  alias ConfluencePhxMirror.Desktop.Web.Page

  @site "https://acme.atlassian.net"
  @secret "a-secret-nobody-may-print"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-secret-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous_home = Application.get_env(:confluence_phx_mirror, :workspace_home)
    previous_store = Application.get_env(:confluence_phx_mirror, :desktop_credentials)
    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Memory)

    on_exit(fn ->
      Credentials.delete(Settings.account(@site))
      restore(:workspace_home, previous_home)
      restore(:desktop_credentials, previous_store)
      File.rm_rf!(home)
    end)

    File.mkdir_p!(Settings.root())
    File.write!(Settings.file(), JSON.encode_to_iodata!(%{"site" => @site}))

    # The field's state is "is a secret stored for this way of signing in", and
    # this file is about a workspace that has none: the store is shared by the
    # whole run, so the precondition is stated rather than inherited.
    Credentials.delete(Settings.account(@site))
    Credentials.delete(Settings.oauth_account(@site))

    :ok
  end

  # The one field this file is about: another input on the form is required (the
  # site's address), so asking the whole page would answer a different question.
  defp secret_field(html) do
    [tag] = Regex.run(~r/<input name="secret"[^>]*>/, html)
    tag
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  test "a workspace with no token yet is asked for one, and says where it goes" do
    html = Page.setup(%{})

    assert secret_field(html) =~ "required"
    refute html =~ "Stored for this site"
    assert html =~ "credential store"
  end

  test "a workspace whose token is stored says so in the field, and asks for nothing" do
    :ok = Credentials.put(Settings.account(@site), @secret)

    html = Page.setup(%{})

    assert secret_field(html) =~ "Stored for this site — type to replace it"
    assert html =~ "Leave this empty to keep it"
    refute secret_field(html) =~ "required"
  end

  test "the token itself is never in the page" do
    :ok = Credentials.put(Settings.account(@site), @secret)

    refute Page.setup(%{}) =~ @secret
  end

  # The trap: an application's workspace holds a stored client secret, the
  # person switches to a browser session, the field says "stored for this site —
  # leave it empty", and the save was refused for a secret the form had said it
  # had. The field now describes the way of signing in that is chosen.
  test "switching how it signs in asks for that way's secret" do
    an_application_with_a_stored_secret()

    html = Page.setup(%{auth_mode: "cookie"})

    assert secret_field(html) =~ "required"
    refute secret_field(html) =~ "Stored for this site"
    assert html =~ "session cookie (JSESSIONID)"
    assert html =~ "belongs to the other way of signing in"
  end

  test "the way of signing in already stored still offers to keep its secret" do
    an_application_with_a_stored_secret()

    html = Page.setup(%{auth_mode: "client_credentials"})

    refute secret_field(html) =~ "required"
    assert secret_field(html) =~ "Stored for this site"
  end

  defp an_application_with_a_stored_secret do
    File.write!(
      Settings.file(),
      JSON.encode_to_iodata!(%{"site" => @site, "auth" => %{"mode" => "client_credentials"}})
    )

    :ok = Credentials.put(Settings.oauth_account(@site), @secret)

    on_exit(fn -> Credentials.delete(Settings.oauth_account(@site)) end)
  end
end
