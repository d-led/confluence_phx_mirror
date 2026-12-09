defmodule ConfluencePhxMirror.Sync.Stop do
  @moduledoc """
  A run being told to end — a person's stop, a paused mirror, or a site that
  throttled the client past every retry.

  This is not a failure and not an exception, so it does not travel as one. It
  travels the way Erlang says a process stops: the work calls `now/1` and dies
  with `{:sync_stop, reason}` on the link it shares with the process that owns
  the run row, and that process — and only that one — reads the reason and
  records the outcome. A page in flight is its own transaction and rolls back
  with it; the pages already written stay.

  An exception was the wrong shape twice over. It has to be caught somewhere,
  which turns every layer between the check and the catcher into a place that
  must remember not to swallow it; and an exception *struct* carried on an exit
  reason is an exception pretending to be a message — the parent then matches on
  `%Paused{}` to learn something a plain term should have said. `raise` is still
  how this codebase reports a page that broke; it is not how it says "stop".

  The reasons, and what each one means for the run's row:

    * `:cancelled` — a person pressed stop. OTP says the same thing as
      `:shutdown`, and that is mapped here too.
    * `{:paused, sentence}` — the mirror was set to stop reading, or the site
      asked to be left alone and said why;
    * `{:refused, errors}` — the site refused read after read, and the run was
      the problem rather than the page.
  """

  @type reason :: :cancelled | {:paused, String.t()} | {:refused, [map()]}

  # What a stop looks like once it has crossed a link. One atom of its own, so a
  # crash can never be mistaken for a person's press.
  @tag :sync_stop

  @doc "Ends the work in flight. The process that owns the run says what it meant."
  @spec now(reason()) :: no_return()
  def now(reason), do: exit({@tag, reason})

  @doc """
  The stop an exit reason carries, or `nil` when it is a crash rather than a
  request — `:shutdown` included, because that is how OTP asks.
  """
  @spec asked(term()) :: reason() | nil
  def asked({@tag, reason}), do: reason
  def asked(:shutdown), do: :cancelled
  def asked(_crash), do: nil

  @doc "The sentence a run's row carries for a stop."
  @spec message(reason()) :: String.t()
  def message(:cancelled), do: "stopped on request"

  def message({:paused, sentence}), do: "paused: #{sentence}"

  def message({:refused, errors}) do
    count = length(errors)
    %{reason: first} = List.last(errors)

    "stopped after the site refused #{count} reads in a row: " <>
      ConfluencePhxMirror.Confluence.ErrorText.describe(first) <>
      ". Nothing further was asked — check that the connection's token or " <>
      "session can read this space, then start the sync again."
  end
end
