defmodule ConfluencePhxMirror.Jobs.ProgressTest do
  @moduledoc """
  How a job reports itself to the dashboard: the tone an operator should read
  its state in, and the numbers the run has reached so far.

  A `partial` run finished with pages it could not copy, so it is a warning;
  a run still going is neither good nor bad yet.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Jobs.Progress
  alias ConfluencePhxMirror.Sync.SyncRun

  test "each status carries the tone it should be read in" do
    tones =
      for status <- ~w(running succeeded partial cancelled failed unheard_of) do
        {_status, tone} = Progress.state(%SyncRun{status: status})
        tone
      end

    assert tones == [:running, :ok, :warn, :idle, :error, :idle]
  end

  test "a run still going reports the pages it has reached, not the ones it will keep" do
    run = %SyncRun{status: "running", stats: %{"pages" => 120}}

    assert Progress.summary(run) == "120 pages so far"
  end

  test "a run that ended badly says at which page it ended" do
    run = %SyncRun{status: "failed", stats: %{"pages" => 7}}

    assert Progress.summary(run) == "failed after 7 pages"
  end

  test "a finished run reports what it listed and what it changed" do
    run = %SyncRun{status: "succeeded", stats: %{"pages" => 9, "changed" => 2}}

    assert Progress.summary(run) == "9 listed · 2 changed"
  end
end
