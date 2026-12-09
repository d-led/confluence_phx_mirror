defmodule ConfluencePhxMirror.Sync.Refused do
  @moduledoc """
  Raised when the site refuses so many reads that the run is the problem.

  A `403` on one page is a restricted page, and the run carries on. A `403` on
  twenty in a row is the site answering the question: this account cannot read
  this space, or the credential in force is not the one the person believes.
  Asked 1,472 more times it says the same thing, and the run spends an hour
  collecting one sentence it could have reported in the first minute.

  Carries the refusals the run had collected, so the row it writes names the
  site's own words rather than a count.
  """

  defexception [:message, :refusals]

  @doc "The message for a run stopped by `count` refusals, the newest first."
  @spec exception(list()) :: t()
  def exception(refusals) do
    count = length(refusals)
    %{reason: first} = List.last(refusals)

    %__MODULE__{
      message:
        "stopped after the site refused #{count} reads in a row: " <>
          ConfluencePhxMirror.Confluence.ErrorText.describe(first) <>
          ". Nothing further was asked — check that the connection's token or " <>
          "session can read this space, then start the sync again.",
      refusals: refusals
    }
  end

  @type t :: %__MODULE__{message: String.t(), refusals: list()}
end
