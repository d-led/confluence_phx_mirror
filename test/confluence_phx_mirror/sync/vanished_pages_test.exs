defmodule ConfluencePhxMirror.Sync.VanishedPagesTest do
  @moduledoc """
  A page named by the comment window that the site will not answer for.

  It happens between the question and the read: a page is deleted, an
  administrator takes the space away, a read dies. The run carries on with the
  rest and says what it could not read — and a page that is simply gone is not
  one of those, because there is nothing left to mirror.
  """

  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Confluence.VanishingSource
  alias ConfluencePhxMirror.Sync

  setup do
    demo_snapshot!()
    :ok
  end

  test "the run keeps its pages and names the ones it could not read" do
    assert {:ok, run} =
             Sync.run(:incremental, source: VanishingSource, since: DateTime.utc_now())

    reasons = Enum.map(run.stats["errors"], & &1["reason"])

    # Gone is not a failure: the site says the page is not there, and the mirror
    # has nothing to bring in.
    assert length(reasons) == 2

    # A refusal is the site's answer about a page it does have, and a read that
    # died is the run's own trouble: both are said.
    assert Enum.any?(reasons, &(&1 =~ "administrator" or &1 =~ "refused"))
    assert Enum.any?(reasons, &(&1 =~ "died"))
  end
end
