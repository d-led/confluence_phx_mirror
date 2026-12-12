defmodule ConfluencePhxMirror.Sync.SyncRunTest do
  @moduledoc """
  One run row, as the screens read it.

  The trigger is the only field with a history: it used to be one key of `stats`
  and it is a column now, so the reader has to answer for both shapes until an
  operator has moved the old rows across.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Sync.SyncRun

  test "a run says why it happened" do
    run = %SyncRun{trigger: "the hourly schedule", stats: %{}}

    assert SyncRun.trigger(run) == "the hourly schedule"
  end

  test "a run nobody asked for has no trigger" do
    assert SyncRun.trigger(%SyncRun{trigger: nil, stats: %{"pages" => 3}}) == nil
  end

  test "a row written before the column keeps its answer in the stats it wrote" do
    run = %SyncRun{trigger: nil, stats: %{"trigger" => "the admin dashboard, by ops@acme.com"}}

    assert SyncRun.trigger(run) == "the admin dashboard, by ops@acme.com"
  end

  # A run still going has written the number it has reached, not the list of
  # errors it will keep at the end; a finished one wrote the list. Both answer
  # "how many pages failed so far", so `summary/1` answers with a count.
  test "a run that is still going counts the errors it has reached" do
    run = %SyncRun{stats: %{"errors_so_far" => 7}}

    assert %{errors: 7} = SyncRun.summary(run)
  end

  test "a run that has finished counts the errors it kept" do
    errors = [%{"kind" => "page"}, %{"kind" => "attachment"}]

    assert %{errors: 2} = SyncRun.summary(%SyncRun{stats: %{"errors" => errors}})
  end

  # The screen names the question the run asked, and "people" is not one of the
  # words an operator reading a sync log would recognise.
  test "each mode is named for the question it asked" do
    labels = for mode <- ["people", "page", "space", "full", nil], do: SyncRun.mode_label(mode)

    assert labels == ["identities", "one page", "one space", "full", "sync"]
  end
end
