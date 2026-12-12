defmodule ConfluencePhxMirror.Confluence.ErrorText do
  @moduledoc """
  What a failure from the site says to a person.

  The clients answer with terms — `{:unauthorized, "<!DOCTYPE html>…"}`,
  `:not_found`, a `%Req.TransportError{reason: :timeout}` — and those are right
  for code. On a screen they are the opposite of help: a window that printed
  `{:unauthorized, …}` told somebody their token had expired and then buried it
  in an HTML body, and a run's row reading `:timeout` says nothing about what to
  do next.

  So the sentences live here, once: the desktop's screens translate through this
  module (`Desktop.Web.Page.describe_error/1`), and so does the error a run
  records (`Sync`), so the sentence a person reads after a failed sync is the one
  they would have read on the screen that prevents it.

  Each sentence names the failure **and the one thing that fixes it**. A message
  that stops at the fact is a message a person has to research.
  """

  @transport [:timeout, :econnrefused, :nxdomain, :closed, :not_connected]

  @doc """
  The failure, in words, with what a person can do about it.

  A string is already words and is returned unchanged; an exception is its own
  message. Anything unrecognised keeps its term in brackets, so a screen says
  "the site could not be read (…)" rather than only "(…)".
  """
  @spec describe(term()) :: String.t()

  # The sentences that do not interpolate anything, keyed by the failure they
  # answer. Each still names the one thing that fixes it.
  #
  # The token: the one failure a person repairs in a minute, and the one this
  # used to spell as a tuple with an HTML body in it. The sentence names both
  # doors, because a Data Center install answers the same 401 for an expired
  # `JSESSIONID` as for a revoked token, and "paste a new token" is the wrong
  # instruction for the first.
  #
  # 403 is both "wrong token" and "right token, no permission", so the sentence
  # names both; a person who deliberately reads a space they were not given must
  # not be told their token is wrong.
  #
  # Reachable and answering, so the address is nearly right: this is the shape of
  # the wrong edition, which is the mistake the form can prevent and does not.
  #
  # Whether a workspace holds an address at all is this guard's other answer: a
  # client with a token and no site is a site that cannot be reached whatever the
  # token is, which reads to a person as a token that was not saved.
  @constant %{
    unauthorized:
      "the site refused the credential (HTTP 401 Unauthorized). A Confluence API " <>
        "token expires and can be revoked, and a session cookie dies with the " <>
        "browser session it came from — open the connection and paste a fresh one.",
    forbidden:
      "the site took the token but would not let it read this (HTTP 403 Forbidden). " <>
        "The account needs permission on the site — and an Atlassian API token must belong to that account.",
    not_found:
      "the site answered 404 Not Found. It is reachable, so the address or the edition is wrong: " <>
        "a Cloud site is read under /wiki, a Data Center install on its own address.",
    host_not_allowed:
      "the site's address is missing, or its answer pointed at another address that " <>
        "this tool will not follow. Open the connection and check the site's URL."
  }

  # A page's details are three reads — restrictions, comments, files — and the
  # sentence is about the read that failed, not about the page. A run records
  # `{:exit, reason}` for a page that died rather than answered and
  # `{:error, reason}` for one that refused; the reason is the news.
  @wrapped [:restrictions, :comments, :attachments, :error, :exit]

  # A failure has one of five shapes: no answer, an atom, words, a tuple, or a
  # map (a transport error or an exception). The shape picks the family, the
  # family picks the sentence.
  def describe(nil), do: "the site did not answer"
  def describe(reason) when is_atom(reason), do: atom_text(reason)
  def describe(reason) when is_binary(reason), do: reason
  def describe(reason) when is_tuple(reason), do: tuple_text(reason)
  def describe(%{} = map), do: map_text(map)
  def describe(reason), do: unknown(reason)

  defp atom_text(reason) do
    case Map.fetch(@constant, reason) do
      {:ok, sentence} ->
        sentence

      :error ->
        if reason in @transport, do: transport(reason), else: unknown(reason)
    end
  end

  defp tuple_text({:unauthorized, _detail}), do: Map.fetch!(@constant, :unauthorized)
  defp tuple_text({:forbidden, _detail}), do: Map.fetch!(@constant, :forbidden)
  defp tuple_text({:throttled, seconds}), do: throttled_text(seconds)
  defp tuple_text({:http, status, _detail}) when is_integer(status), do: http_text(status)
  defp tuple_text({wrapped, reason}) when wrapped in @wrapped, do: describe(reason)
  defp tuple_text(tuple), do: unknown(tuple)

  # The client asked too much of the site for a while, and the site said so with
  # a number. Not the page's failure: the run stops as paused, keeps what it
  # wrote, and comes back to the rest.
  defp throttled_text(seconds) do
    "the site is rate-limiting this machine (HTTP 429 Too Many Requests) and asked " <>
      "to be left alone for #{seconds}s. The sync stopped and keeps what it wrote; " <>
      "the next run reads the rest, and a lower pace on the connection is what stops it " <>
      "happening again."
  end

  defp http_text(status) do
    "the site answered HTTP #{status} (#{reason_phrase(status)}). " <> advice(status)
  end

  # The machine's side of the conversation. These say where to look, because a
  # timeout and an empty address are different problems.
  defp map_text(%Req.TransportError{reason: reason}), do: transport(reason)
  defp map_text(%Mint.TransportError{reason: reason}), do: transport(reason)
  defp map_text(%{__exception__: true} = error), do: Exception.message(error)
  defp map_text(map), do: unknown(map)

  # Anything unrecognised keeps its term in brackets, so a screen says "the site
  # could not be read (…)" rather than only "(…)".
  defp unknown(reason), do: "the site could not be read (#{inspect(reason)})"

  defp transport(:timeout) do
    "the site did not answer in time. A large space takes a while, but a connection that times out " <>
      "at once is an address, or a proxy between this machine and the site."
  end

  defp transport(:econnrefused) do
    "the connection was refused — nothing is listening at that address. Check the port, and that the site is up."
  end

  defp transport(:nxdomain) do
    "the address does not resolve — the site's name is misspelt, or this machine has no DNS for it."
  end

  defp transport(:closed), do: "the connection closed before the site answered. Try again."

  defp transport(reason) do
    "the site could not be reached (#{reason}). Check the address and this machine's network."
  end

  defp advice(status) when status >= 500,
    do: "That is the site's own trouble — trying again later is all there is to do."

  defp advice(429),
    do: "The site is rate-limiting this machine; the sync pauses and comes back to the rest."

  defp advice(_status),
    do: "The connection form names the edition and the address; check both against the site."

  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(429), do: "Too Many Requests"
  defp reason_phrase(status) when status >= 500, do: "server error"
  defp reason_phrase(_other), do: "unexpected answer"
end
