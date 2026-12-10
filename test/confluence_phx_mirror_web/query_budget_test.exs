defmodule ConfluencePhxMirrorWeb.QueryBudgetTest do
  @moduledoc """
  How many queries a screen costs.

  An N+1 shows up here as a number that grows with the content, not as a
  stopwatch. Each case pins the budget one page may spend, so a `preload` that
  quietly disappeared fails the suite instead of slowing a reader down.

  These budgets run over the demo snapshot; `ScaleTest` holds the same shapes to
  a budget with a thousand spaces behind them.
  """
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.QueryCounter

  setup %{conn: conn} do
    demo_snapshot!()
    # The budgets below are the administrator's screens as built; a reader whose
    # permissions have to be consulted costs a few statements more.
    {:ok, conn: log_in_admin(conn)}
  end

  # The home page currently spends two queries per space (a space read and a
  # page read), which is the finding this guard was written for: the ceiling is
  # today's number, so it can only go down. The totals it prints are cached
  # against a version probe, which is two of these queries on a cold cache.
  #
  # The shell itself costs two: the space switcher is a LiveView rendered into
  # every page, and it reads the window of spaces it offers (one), and telling
  # whether a personal space is mirrored is an existence check on the screens
  # that count readership (one). Neither grows with the content.
  test "the home page loads its content in a bounded number of queries", %{conn: conn} do
    queries = QueryCounter.count(fn -> get(conn, ~p"/") end)

    assert queries <= 14, "home page issued #{queries} queries"
  end

  # The space landing (`/spaces/:key`) is the space home page — the screen the
  # page's own URL renders — so it carries the page view's cost, one space
  # lookup included; the overview it falls back to, and which
  # `/spaces/:key/overview` renders, is cheaper than that. Both are today's
  # numbers, so they can only go down.
  #
  # The first request of a test builds the caches the totals live in, which is
  # why the budget is pinned on the answer after one warm-up.
  test "a space's landing page does not query per page", %{conn: conn} do
    get(conn, ~p"/spaces/ENG/overview")

    overview = QueryCounter.count(fn -> get(conn, ~p"/spaces/ENG/overview") end)
    landing = QueryCounter.count(fn -> get(conn, ~p"/spaces/ENG") end)

    assert overview <= 18, "space overview issued #{overview} queries"
    assert landing <= 27, "space landing issued #{landing} queries"
  end

  # A page renders the readers badge twice: the rail names who is here, and the
  # metadata row repeats the count where the rail is hidden. The second
  # `PagePresenceLive` mounts with the rail's, and each mount asks one question —
  # whether the reader may read the page with the id it was handed — so the
  # ceiling below carries one extra statement for the second badge, not three.
  #
  # The rail's Watch island is the other fixed cost: it mounts in a process of
  # its own and does not take the render's word for what the reader may watch —
  # it resolves the page and the space it was handed and asks once for the
  # reader's watch list. A constant handful, not one per row on the screen.
  test "deep page rendering stays bounded", %{conn: conn} do
    get(conn, "/spaces/ENG/pages/1002/Architecture+Overview")

    queries =
      QueryCounter.count(fn -> get(conn, "/spaces/ENG/pages/1002/Architecture+Overview") end)

    assert queries <= 14, "page view issued #{queries} queries"
  end

  # "rate" is a word the mirror knows few of, which is the case the fragment pass
  # was written for: when a one-word query comes up short, the same word is asked
  # again as a fragment ("scal" finds "Escalation"). That second pass is three
  # statements — its own query, the pages it returns and their spaces — and it
  # costs nothing for a query that fills the page, which is why the ceiling moved
  # by exactly those three and not by a number that grows with the content.
  test "search and the people directory stay bounded", %{conn: conn} do
    search = QueryCounter.count(fn -> get(conn, ~p"/search?q=rate") end)
    people = QueryCounter.count(fn -> get(conn, ~p"/people") end)

    assert search <= 22, "search issued #{search} queries"
    assert people <= 12, "people directory issued #{people} queries"
  end

  # A reader's page view is where the permission rule is consulted, and it is
  # consulted three times: the controller decides whether to answer at all, and
  # the readers badge is rendered twice (the rail's and the count on a narrow
  # screen). Each answer is one statement — the rule the listings narrow with,
  # asked of the page's Confluence id — where deciding it from the row took four:
  # the page's space, that space's permissions, the page's restrictions, and the
  # space again.
  test "a reader's page view asks the permission rule in one statement a piece", %{conn: conn} do
    conn = log_in(conn, user_fixture(%{email: "reader@example.com"}))
    page = "/spaces/ENG/pages/1002/Architecture+Overview"
    get(conn, page)

    queries = QueryCounter.count(fn -> get(conn, page) end)

    assert queries <= 30, "a reader's page view issued #{queries} queries"
  end
end
