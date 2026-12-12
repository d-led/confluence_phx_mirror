defmodule ConfluencePhxMirror.Sync.GroupFaultsTest do
  @moduledoc """
  What a run says when the site will not answer about people.

  A group that is gone is an empty roster, not a failure a reader should see; a
  read the site refuses is an error the run carries and carries on past. The
  people run is the one that asks, so these are its answers.
  """

  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Confluence.{GroupFaultSource, RosterPagingSource}
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.TestConfig

  setup do
    demo_snapshot!()
    :ok
  end

  describe "a group the site will not answer for" do
    test "a group that no longer exists is an empty roster, not an error" do
      TestConfig.put(:group_fault, {:error, :not_found})

      assert {:ok, run} = Sync.run(:people, source: GroupFaultSource)

      assert run.stats["errors"] == []
    end

    test "a source that cannot read rosters is not an error either" do
      TestConfig.put(:group_fault, {:error, :not_supported})

      assert {:ok, run} = Sync.run(:people, source: GroupFaultSource)

      assert run.stats["errors"] == []
    end

    test "a refusal is an error the run carries, one per group, and carries on past" do
      TestConfig.put(:group_fault, {:error, :forbidden})

      assert {:ok, run} = Sync.run(:people, source: GroupFaultSource)

      errors = run.stats["errors"]
      assert errors != []
      assert Enum.all?(errors, &(&1["scope"] == "group"))
      # The run finished its other work: it is an answer, not a crash.
      assert run.stats["accounts"] > 0
    end
  end

  describe "a roster the site pages through" do
    test "one page of members is stored for every group the site lists" do
      assert {:ok, run} = Sync.run(:people, source: RosterPagingSource)

      assert run.stats["group_members"] > 0
      assert run.stats["errors"] == []
    end

    test "a failed page is an error, and the run carries on past it" do
      TestConfig.put(:roster_fault, {:error, :timeout})

      assert {:ok, run} = Sync.run(:people, source: RosterPagingSource)

      assert [%{"scope" => "group"} = error | _] = run.stats["errors"]
      assert error["reason"] =~ "did not answer in time"
    end
  end

  describe "a person whose groups the site will not name" do
    test "a site that cannot answer that question is not an error" do
      TestConfig.put(:membership_fault, {:error, :not_supported})

      assert {:ok, run} = Sync.run(:people, source: GroupFaultSource)

      assert run.stats["errors"] == []
    end

    test "an account the site no longer has loses its groups, and is not an error" do
      TestConfig.put(:membership_fault, {:error, :not_found})

      assert {:ok, run} = Sync.run(:people, source: GroupFaultSource)

      assert run.stats["errors"] == []
    end

    test "a refusal is an error that names the account" do
      TestConfig.put(:membership_fault, {:error, :forbidden})

      assert {:ok, run} = Sync.run(:people, source: GroupFaultSource)

      assert [%{"scope" => "account"} = error | _] = run.stats["errors"]
      assert error["id"] != nil
    end
  end
end
