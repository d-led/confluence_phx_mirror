defmodule ConfluencePhxMirrorWeb.SessionControllerTest do
  @moduledoc """
  What a reader gets when they open a sign-in link: a session, or the one
  sentence that says why not.
  """
  use ConfluencePhxMirrorWeb.ConnCase, async: true

  import ConfluencePhxMirror.Fixtures
  import Swoosh.TestAssertions

  alias ConfluencePhxMirror.Accounts
  alias ConfluencePhxMirror.Accounts.LoginToken
  alias ConfluencePhxMirror.Repo
  alias Phoenix.Flash

  describe "a sign-in link" do
    test "signs the reader in and lands them on the mirror", %{conn: conn} do
      user = user_fixture(%{email: "reader@example.com"})
      link = link_for("reader@example.com")

      conn = get(conn, link)

      assert redirected_to(conn) == "/"
      assert get_session(conn, :user_id) == user.id
      assert Flash.get(conn.assigns.flash, :info) =~ "Welcome"
    end

    test "works once: opening it again is not a second sign-in", %{conn: _conn} do
      user_fixture(%{email: "reader@example.com"})
      link = link_for("reader@example.com")

      get(build_conn(), link)

      conn = get(build_conn(), link)

      assert redirected_to(conn) == "/session"
      assert Flash.get(conn.assigns.flash, :error) =~ "not valid"
    end

    test "says a link has expired rather than that it is wrong", %{conn: conn} do
      user = user_fixture(%{email: "reader@example.com"})
      link = expired_link_for(user)

      conn = get(conn, link)

      assert redirected_to(conn) == "/session"
      assert Flash.get(conn.assigns.flash, :error) =~ "expired"
    end

    test "leaves a disabled account disabled", %{conn: conn} do
      user = user_fixture(%{email: "reader@example.com"})
      link = link_for("reader@example.com")
      Accounts.set_disabled(user, true, {:system, "a test"})

      conn = get(conn, link)

      assert redirected_to(conn) == "/session"
      assert Flash.get(conn.assigns.flash, :error) =~ "disabled"
    end
  end

  # Asking for a link says the same thing whether or not that address has
  # access: the sentence is not a way to find out who has an account here.
  describe "asking for a link" do
    test "an address nobody holds is answered like any other", %{conn: conn} do
      conn = conn |> post(~p"/session", %{"user" => %{"email" => "nobody@example.com"}})

      assert redirected_to(conn) == "/"
      assert Flash.get(conn.assigns.flash, :info) =~ "a sign-in link is on its way"
    end

    test "a disabled account is told, because the person cannot fix it", %{conn: conn} do
      user = user_fixture(%{email: "disabled@example.com"})
      Accounts.set_disabled(user, true, {:system, "a test"})

      conn = conn |> post(~p"/session", %{"user" => %{"email" => "disabled@example.com"}})

      assert redirected_to(conn) == "/session"
      assert Flash.get(conn.assigns.flash, :error) =~ "disabled"
    end

    # A relay that refuses the message is not a wrong address: the reader is
    # told the e-mail could not be sent, and the form stays there to try again.
    test "a message the relay refuses is said in words, not as a success", %{conn: conn} do
      user_fixture(%{email: "reader@example.com"})

      ConfluencePhxMirror.TestConfig.put(
        ConfluencePhxMirror.Mailer,
        Keyword.put(
          Application.get_env(:confluence_phx_mirror, ConfluencePhxMirror.Mailer, []),
          :adapter,
          ConfluencePhxMirror.FailingMailer
        )
      )

      conn = conn |> post(~p"/session", %{"user" => %{"email" => "reader@example.com"}})

      assert conn.status == 502
      assert conn.resp_body =~ "Could not send the sign-in e-mail"
    end
  end

  describe "signing out" do
    # The cookie the session lives in is Plug's to delete (`configure_session(drop: true)`),
    # and this harness cannot see that header: the test session is handed in
    # rather than read from a cookie, so there is no cookie to delete. What is
    # the mirror's own is asserted here: the answer, the sentence and the log.
    test "says so, returns home, and leaves a line in the log", %{conn: conn} do
      user = user_fixture(%{email: "leaving@example.com"})

      conn =
        conn
        |> Plug.Test.init_test_session(%{"user_id" => user.id})
        |> delete(~p"/session")

      assert redirected_to(conn) == "/"
      assert Flash.get(conn.assigns.flash, :info) == "Signed out."

      assert [%{action: "user.signed_out", actor_email: "leaving@example.com"}] =
               ConfluencePhxMirror.Audit.search(action: "user.signed_out")
    end
  end

  # The plaintext leaves the mirror only in the e-mail, so a test reads it the
  # way a reader does: from the message that was sent.
  defp link_for(email) do
    {:ok, :sent} = Accounts.request_login(email)

    assert_email_sent(fn mail ->
      [_, path] = Regex.run(~r{(/session/[A-Za-z0-9_-]+)}, mail.text_body)
      send(self(), {:link, path})
      true
    end)

    assert_received {:link, path}
    path
  end

  defp expired_link_for(user) do
    plain = "an-expired-link"

    %LoginToken{}
    |> LoginToken.changeset(%{
      user_id: user.id,
      token_hash: :crypto.hash(:sha256, plain) |> Base.encode16(case: :lower),
      expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)
    })
    |> Repo.insert!()

    "/session/#{plain}"
  end
end
