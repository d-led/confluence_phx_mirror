defmodule ConfluencePhxMirror.Sync.LogTest do
  @moduledoc """
  The live log keeps what a sync is doing, bounded, and hands it to whoever is
  watching — it never blocks or fails the sync itself.
  """
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Sync.Log

  setup do
    Log.clear()
    :ok
  end

  test "an entry is kept and broadcast to whoever is watching" do
    Log.current_run(7)
    Phoenix.PubSub.subscribe(ConfluencePhxMirror.PubSub, Log.topic())

    Log.add(:info, "page created: Budget", page: 42)

    assert_receive {:sync_log, entry, %{counts: counts, held: 1}}
    assert entry.message == "page created: Budget"
    assert entry.level == :info
    assert entry.run_id == 7
    assert entry.details[:page] == 42
    assert counts == %{debug: 0, info: 1, warn: 0, error: 0}
    assert [^entry] = Log.entries()
  end

  test "entries are kept in the order they happened" do
    Log.add(:info, "first")
    Log.add(:warn, "second")

    assert Enum.map(Log.entries(), & &1.message) == ["first", "second"]
  end

  test "a line says whether it is sync progress, a call to the site or the account" do
    Log.add(:debug, "GET /content 200 42 ms", kind: :http, status: 200)
    Log.add(:info, "page created: Budget")

    assert [call, progress] = Log.entries()
    assert call.kind == :http
    assert call.details == %{status: 200}
    assert progress.kind == :sync
  end

  test "the log is a view, not a record: old lines fall off the end" do
    for index <- 1..420, do: Log.add(:debug, "line #{index}")

    entries = Log.entries()

    assert length(entries) == 400
    assert List.last(entries).message == "line 420"
    assert hd(entries).message == "line 21"
  end

  test "the counts follow every line in and out, without walking the log" do
    for _ <- 1..390, do: Log.add(:info, "line")
    for _ <- 1..10, do: Log.add(:warn, "warning")

    assert %{held: 400, counts: %{info: 390, warn: 10}} = Log.snapshot()

    # The ring is full now: ten more warnings push ten info lines out of it.
    for _ <- 1..10, do: Log.add(:warn, "warning")

    assert %{held: 400, counts: %{info: 380, warn: 20, error: 0}} = Log.snapshot()
  end

  test "clearing forgets the lines but keeps the service running" do
    Log.add(:info, "something")
    Log.clear()

    assert %{entries: [], held: 0, counts: %{info: 0}} = Log.snapshot()
  end

  # The desktop's console is a pipe the window reads, and a pipe nobody reads
  # raises `:badarg` from the write itself — in whichever process wrote the line.
  # A sync died that way, several frames below anything it had done.
  test "a console that has gone away does not fail the process that logged" do
    :ok =
      :logger.add_handler(:gone_console, ConfluencePhxMirror.Test.GoneConsole, %{
        level: :all,
        config: %{}
      })

    on_exit(fn -> :logger.remove_handler(:gone_console) end)

    assert :ok = Log.add(:error, "sync failed: the site went away")

    assert [entry] = Log.entries()
    assert entry.message == "sync failed: the site went away"
  end

  # A site that refuses a thousand calls writes more lines than the window
  # holds, and the lines a reader opens the page to find are the errors. A
  # storm of them used to push every error out of the window and leave a page
  # that said the run failed with nothing on it to say why.
  test "a storm of lines does not push the errors out of the window" do
    for n <- 1..Log.limit(), do: Log.add(:debug, "GET /content #{n} 200")

    Log.add(:error, "GET /content 429 — the site is throttling the client")

    for n <- 1..20, do: Log.add(:debug, "GET /content again #{n} 200")

    entries = Log.entries()

    assert Enum.any?(entries, &(&1.message =~ "the site is throttling"))
    assert length(entries) == Log.limit()
    assert Enum.count(entries, &(&1.level == :error)) == 1
  end

  test "the oldest ordinary line is the one that goes" do
    for n <- 1..Log.limit(), do: Log.add(:info, "line #{n}")
    Log.add(:info, "line last")

    messages = Enum.map(Log.entries(), & &1.message)

    refute "line 1" in messages
    assert "line last" in messages
    assert hd(messages) == "line 2"
  end
end
