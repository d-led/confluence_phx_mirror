defmodule ConfluencePhxMirror.Confluence.ErrorTextTest do
  @moduledoc """
  What a failure from the site says on a screen.

  An expired token used to reach the window as `{:unauthorized, "<!DOCTYPE
  html>…"}` — the news was in there, buried in a tuple and an HTML body, and a
  person was left to read it. These cases pin the sentences: each names the
  failure, and each names the thing that fixes it.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Confluence.ErrorText

  # Both doors answer the same 401, so the sentence names both: a Data Center
  # install refusing an expired session and Cloud refusing a revoked token are
  # the same status and a different repair.
  test "a refused credential names both doors, and the fix is pasting a fresh one" do
    sentence = ErrorText.describe({:unauthorized, "<!DOCTYPE html><html>Unauthorized</html>"})

    assert sentence =~ "401"
    assert sentence =~ "API token"
    assert sentence =~ "session cookie"
    assert sentence =~ "paste a fresh one"
    refute sentence =~ "DOCTYPE"
  end

  test "a 403 says permission, not a wrong token" do
    sentence = ErrorText.describe({:forbidden, "<html>Forbidden</html>"})

    assert sentence =~ "403"
    assert sentence =~ "permission"
  end

  test "a 404 points at the edition, which is the mistake the address alone cannot explain" do
    sentence = ErrorText.describe(:not_found)

    assert sentence =~ "404"
    assert sentence =~ "edition"
    assert sentence =~ "/wiki"
  end

  # An answer the client did not name gets the same treatment: the status, what
  # it is called, and where to look — a person reading a row must not have to
  # look up a number.
  test "any other HTTP answer still names the status and where to look" do
    assert ErrorText.describe({:http, 400, ""}) =~ "HTTP 400 (unexpected answer)"
    assert ErrorText.describe({:http, 401, ""}) =~ "HTTP 401 (Unauthorized)"
    assert ErrorText.describe({:http, 403, ""}) =~ "HTTP 403 (Forbidden)"
    assert ErrorText.describe({:http, 404, ""}) =~ "HTTP 404 (Not Found)"
    assert ErrorText.describe({:http, 429, ""}) =~ "HTTP 429 (Too Many Requests)"
    assert ErrorText.describe({:http, 502, ""}) =~ "HTTP 502 (server error)"
  end

  test "a server error says there is nothing to fix here, and a throttle says what stops it" do
    assert ErrorText.describe({:http, 502, ""}) =~ "the site's own trouble"
    assert ErrorText.describe({:http, 429, ""}) =~ "rate-limiting this machine"
  end

  test "a timeout says where to look, because it is not the site saying no" do
    sentence = ErrorText.describe(%Req.TransportError{reason: :timeout})

    assert sentence =~ "did not answer in time"
    assert sentence =~ "proxy"
  end

  test "an answer of the site's own trouble is not blamed on the connection" do
    assert ErrorText.describe({:http, 503, ""}) =~ "the site's own trouble"
  end

  test "a run's wrapped failure reads as the failure itself" do
    assert ErrorText.describe({:exit, {:unauthorized, ""}}) ==
             ErrorText.describe({:unauthorized, ""})
  end

  test "an unknown term still says what it is about" do
    sentence = ErrorText.describe(:something_new)

    assert sentence =~ "the site could not be read"
    assert sentence =~ "something_new"
  end

  # A client holding a token and no address answers this, and it is the reason a
  # window once blamed the token for a site it had never been given the address
  # of.
  test "a client with no address says the address is the problem, not the token" do
    sentence = ErrorText.describe(:host_not_allowed)

    assert sentence =~ "address is missing"
    assert sentence =~ "check the site's URL"
  end

  test "a sentence that is already words is left alone" do
    assert ErrorText.describe("the site said no") == "the site said no"
  end

  # Each transport reason says where to look, because a timeout and a misspelt
  # address are different repairs — and the generic answer still names the
  # reason it was given.
  test "every transport failure says what it is" do
    answers = [
      {:timeout, "did not answer in time"},
      {:econnrefused, "nothing is listening"},
      {:nxdomain, "does not resolve"},
      {:closed, "closed before the site answered"},
      {:not_connected, "could not be reached"}
    ]

    for {reason, expected} <- answers do
      assert ErrorText.describe(%Req.TransportError{reason: reason}) =~ expected
      assert ErrorText.describe(reason) =~ expected
    end
  end

  test "a Mint transport error, an exception and an unknown map all read as words" do
    assert ErrorText.describe(%Mint.TransportError{reason: :timeout}) =~ "did not answer in time"
    assert ErrorText.describe(%RuntimeError{message: "boom"}) == "boom"
    assert ErrorText.describe(%{some: :map}) =~ "the site could not be read"
  end

  test "a throttled answer says how long the site asked to be left alone" do
    assert ErrorText.describe({:throttled, 30}) =~ "left alone for 30s"
  end
end
