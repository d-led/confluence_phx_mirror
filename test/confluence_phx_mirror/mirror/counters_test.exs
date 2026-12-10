defmodule ConfluencePhxMirror.Mirror.CountersTest do
  @moduledoc """
  The counters the home page prints: computed once per version of the content,
  and recomputed the moment the content moves.
  """

  use ConfluencePhxMirror.DataCase, async: false

  @moduletag :empty_mirror

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.QueryCounter
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SyncRun
  alias ConfluencePhxMirror.TestConfig

  test "a quiet mirror answers from memory after the first question" do
    space = space_fixture()
    page_fixture(space)

    assert QueryCounter.count(fn -> Mirror.stats() end) == 2
    assert QueryCounter.count(fn -> Mirror.stats() end) == 1
  end

  test "a page arriving moves the totals" do
    space = space_fixture()
    page_fixture(space)

    assert %{pages: 1} = Mirror.stats()

    page_fixture(space)

    assert %{pages: 2} = Mirror.stats()
  end

  test "each space's count follows its own pages" do
    space = space_fixture(%{key: "CNT", name: "Counted"})
    page_fixture(space)

    assert [{^space, 1}] = Mirror.spaces_with_counts()

    page_fixture(space)

    assert [{^space, 2}] = Mirror.spaces_with_counts()
  end

  test "the footer's last run is kept, and a finished run is the one it names" do
    finished = DateTime.utc_now() |> DateTime.truncate(:second)

    assert QueryCounter.count(fn -> Sync.last_successful_run() end) > 1
    assert QueryCounter.count(fn -> Sync.last_successful_run() end) == 1

    %SyncRun{source: "test", mode: "page", scope: "one page", trigger: "a test"}
    |> SyncRun.changeset(%{status: "succeeded", started_at: finished, finished_at: finished})
    |> Repo.insert!()

    assert %SyncRun{status: "succeeded"} = Sync.last_successful_run()
  end

  test "a table that fills is dropped rather than grown" do
    TestConfig.put(:counters_max_entries, 3)

    for i <- 1..6, do: Mirror.Counters.fetch({:probe, i}, fn -> i end)

    assert :ets.info(Mirror.Counters, :size) <= 3
    # A dropped entry is read again, not lost: the same question is answered.
    assert Mirror.Counters.fetch({:probe, 1}, fn -> :read_again end) == :read_again
  end

  test "permissions arriving are noticed without a page or space changing" do
    space = space_fixture(%{key: "HIDDEN", name: "Hidden"})

    refute Mirror.any_permissions?()

    {:ok, _} =
      Mirror.replace_space_permissions(space, [
        %{subject_type: "user", subject_key: "someone@example.com"}
      ])

    assert Mirror.any_permissions?()
  end

  test "a catalogue that was swapped out is counted again, not answered from memory" do
    space = space_fixture()
    page = page_fixture(space)

    assert %{comments: 0} = Mirror.stats()

    # A comment moves no page and no space, so the version the totals were
    # computed from stands — the way a rollback leaves it, and the reason a
    # swapped catalogue needs telling rather than noticing.
    comment_fixture(page)
    assert %{comments: 0} = Mirror.stats()

    assert :ok = Mirror.forget_totals()

    assert %{comments: 1} = Mirror.stats()
  end

  test "warming the totals leaves the reader after a sync one query" do
    space = space_fixture()
    page_fixture(space)

    assert QueryCounter.count(fn -> Mirror.stats() end) == 2

    Mirror.forget_totals()
    assert :ok = Mirror.warm_totals()

    assert QueryCounter.count(fn -> Mirror.stats() end) == 1
  end
end
