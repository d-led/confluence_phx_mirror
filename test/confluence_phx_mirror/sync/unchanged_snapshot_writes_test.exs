defmodule ConfluencePhxMirror.Sync.UnchangedSnapshotWritesTest do
  @moduledoc """
  A snapshot over a site that has not changed writes nothing.

  A group's membership used to be deleted and re-inserted on every run, whether
  or not the site had said anything new: every row of the group locked for no
  change, and two runs over the same unchanged site — a test file's setup, a
  scheduled sync overlapping a pressed one — each holding what the other waits
  for, which Postgres answers with `deadlock detected`. The rows are also what an
  administrator has already seen; leaving them alone is the honest shape of
  "nothing changed".
  """

  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Mirror.GroupMember
  alias ConfluencePhxMirror.Repo

  setup do
    demo_snapshot!()
    :ok
  end

  test "a second snapshot leaves the membership it read the first time" do
    stored = memberships()

    assert stored != []

    demo_snapshot!()

    assert memberships() == stored
  end

  defp memberships do
    Repo.all(
      from m in GroupMember,
        order_by: [asc: m.group_key, asc: m.subject_key],
        select: {m.id, m.group_key, m.subject_key, m.inserted_at}
    )
  end
end
