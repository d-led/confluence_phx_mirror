defmodule ConfluencePhxMirror.ApplicationStartupTest do
  @moduledoc """
  What a replica says about its bootstrap pull, and when it says nothing.

  A container that comes up on a paused mirror used to look like one that came
  up empty and found nothing to do; the line is how an operator tells them
  apart, so each answer has its own.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ConfluencePhxMirror.Application, as: MirrorApplication

  # The suite logs at `:warning`, and two of these answers are `:info`.
  setup do
    previous = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn -> Logger.configure(level: previous) end)
  end

  test "nothing to do is not logged at all" do
    assert capture_log(fn -> MirrorApplication.log_startup_pull(:off) end) == ""
    assert capture_log(fn -> MirrorApplication.log_startup_pull(:not_empty) end) == ""
  end

  test "a paused mirror says why nothing was queued" do
    assert capture_log(fn -> MirrorApplication.log_startup_pull(:paused) end) =~
             "bootstrap sync skipped: the mirror is paused"
  end

  test "an empty mirror says the pull was queued" do
    assert capture_log(fn -> MirrorApplication.log_startup_pull({:ok, %{id: 1}}) end) =~
             "bootstrap sync queued: the mirror is empty"
  end

  test "a pull that could not be queued is a warning that names the reason" do
    log = capture_log(fn -> MirrorApplication.log_startup_pull({:error, :noproc}) end)

    assert log =~ "[warning]"
    assert log =~ "could not queue the bootstrap sync: :noproc"
  end
end
