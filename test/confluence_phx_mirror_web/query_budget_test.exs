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
  # The shell costs one: the window of spaces the sidebar draws and the switcher
  # offers, read once by `Plugs.SiteContext` and handed to both — the islands
  # take it through `assign_new` instead of reading it again.
  test "the home page loads its content in a bounded number of queries", %{conn: conn} do
    queries = QueryCounter.count(fn -> get(conn, ~p"/") end)

    assert queries <= 9, "home page issued #{queries} queries"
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

    assert overview <= 11, "space overview issued #{overview} queries"
    assert landing <= 13, "space landing issued #{landing} queries"
  end

  # The rail's readers badge is rendered twice (the rail's, and the count where
  # the rail is hidden), and the rail's Watch island mounts beside it. All ask
  # the request's own reader, handed in through `assign_new`, so none reads an
  # account the request already loaded. The Watch island is handed this page and
  # its space the same way, and whether the reader already watches them is the
  # socket's question — nothing about the two controls is in the answer. The
  # shell's space window is a menu's contents, so the screen's own tree is what
  # the sidebar draws and the switcher asks for its list when it connects. What
  # is left is the content version, the request's own reader, and the page — the
  # readable-pages rule rides inside that last statement (`find_page_by_path/3`
  # narrows by it), so the page is not read and then judged.
  test "deep page rendering stays bounded", %{conn: conn} do
    get(conn, "/spaces/ENG/pages/1002/Architecture+Overview")

    queries =
      QueryCounter.count(fn -> get(conn, "/spaces/ENG/pages/1002/Architecture+Overview") end)

    assert queries <= 3, "page view issued #{queries} queries"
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

    assert search <= 16, "search issued #{search} queries"
    assert people <= 6, "people directory issued #{people} queries"
  end

  # A reader's page view is where the permission rule is consulted, and it is
  # consulted once — inside the statement that reads the page: `find_page_by_path/3`
  # takes the readable-pages rule and finds nothing for a page outside the
  # reader's reach, which is the same 404 an unmirrored page gets. Asking after
  # the page was read cost a round trip on every page view, which is why this
  # budget is 4 and not the 5 it was (nor the 14 before that). The readers badge
  # used to ask it too, once per shape (the rail's and the count on a narrow
  # screen), for a page the request had already opened. The reader itself is
  # read once, by the request, and the islands are handed that copy; the reader's
  # groups are read once, too, and the same list answers whether a group makes
  # them an administrator.
  test "a reader's page view asks the permission rule once", %{conn: conn} do
    conn = log_in(conn, user_fixture(%{email: "reader@example.com"}))
    page = "/spaces/ENG/pages/1002/Architecture+Overview"
    get(conn, page)

    queries = QueryCounter.count(fn -> get(conn, page) end)

    assert queries <= 4, "a reader's page view issued #{queries} queries"
  end
end
