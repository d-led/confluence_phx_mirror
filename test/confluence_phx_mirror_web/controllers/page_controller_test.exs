defmodule ConfluencePhxMirrorWeb.PageControllerTest do
  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Settings

  setup %{conn: conn} do
    demo_snapshot!()
    # The home rail and the feeds list what a reader may open; these cases are
    # an administrator's, who sees the restricted spaces too.
    {:ok, conn: log_in_admin(conn)}
  end

  test "GET / renders the mirror home with spaces and freshness", %{conn: conn} do
    html = conn |> get(~p"/") |> html_response(200)

    assert html =~ "mirror of the demo snapshot"
    assert html =~ "Engineering Handbook"
    assert html =~ "Product Hub"
    assert html =~ "Search the mirror"
    assert html =~ "Freshness"
  end

  # A label is the one list that spans spaces, so each row has to name the space
  # it came from: a link built for one space sends the reader to a page that
  # space does not have.
  test "a label lists pages from several spaces, each linked to its own", %{conn: conn} do
    architecture = space_fixture(%{name: "Architecture", key: "ARCH"})
    handbook = space_fixture(%{name: "Engineering Handbook", key: "ENG2"})

    page_fixture(architecture, %{title: "System Overview", labels: ["design"]})
    handbook_page = page_fixture(handbook, %{title: "Runbook", labels: ["design"]})

    for page <- ConfluencePhxMirror.Mirror.pages_in_space(architecture.id),
        do: ConfluencePhxMirror.Mirror.replace_labels(page, ["design"])

    ConfluencePhxMirror.Mirror.replace_labels(handbook_page, ["design"])

    document =
      conn
      |> get(~p"/labels/design")
      |> html_response(200)
      |> LazyHTML.from_fragment()

    hrefs = document |> LazyHTML.query("a[href*='/pages/']") |> LazyHTML.attribute("href")

    assert Enum.any?(hrefs, &String.starts_with?(&1, "/spaces/ARCH/pages/"))
    assert Enum.any?(hrefs, &String.starts_with?(&1, "/spaces/ENG2/pages/"))
  end

  test "the landing page searches from the top bar, where every other page does", %{conn: conn} do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(document, "header #header-search-input")) == 1
    assert Enum.empty?(LazyHTML.query(document, "main #header-search-input"))
  end

  test "a live doc says what it is, and an ordinary page does not", %{conn: conn} do
    make_live_doc(1007)

    live_doc =
      conn
      |> get(~p"/spaces/ENG/pages/1007/Meeting+Notes")
      |> html_response(200)
      |> LazyHTML.from_fragment()

    page =
      conn
      |> get(~p"/spaces/ENG/pages/1002/Architecture+Overview")
      |> html_response(200)
      |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(live_doc, "#page-live-doc")) == 1
    assert Enum.empty?(LazyHTML.query(page, "#page-live-doc"))
  end

  # The rail that carried the export links is hidden on a narrow window, and a
  # reader on a laptop was left with no way to take a page they may read. The
  # page's own row carries both copies at every width — a copy is a read, so the
  # site asks for no permission beyond reading the page.
  test "a page offers its own copies in the page's row, at any width", %{conn: conn} do
    document =
      conn
      |> get(~p"/spaces/ENG/pages/1002/Architecture+Overview")
      |> html_response(200)
      |> LazyHTML.from_fragment()

    assert ["/spaces/ENG/pages/1002/export.md"] =
             document |> LazyHTML.query("#page-meta #page-export-markdown") |> hrefs()

    assert ["/spaces/ENG/pages/1002/export.zip"] =
             document |> LazyHTML.query("#page-meta #page-export-zip") |> hrefs()
  end

  test "a reader who is not an administrator is offered the copies too", %{conn: conn} do
    conn =
      conn
      |> log_in(user_fixture(%{email: "reader@example.com"}))
      |> recycle()

    document =
      conn
      |> get(~p"/spaces/ENG/pages/1002/Architecture+Overview")
      |> html_response(200)
      |> LazyHTML.from_fragment()

    assert ["/spaces/ENG/pages/1002/export.md"] =
             document |> LazyHTML.query("#page-meta #page-export-markdown") |> hrefs()

    assert conn |> get(~p"/spaces/ENG/pages/1002/export.md") |> Map.fetch!(:status) == 200
  end

  defp hrefs(document), do: LazyHTML.attribute(document, "href")

  defp make_live_doc(confluence_id) do
    {:ok, page} = ConfluencePhxMirror.Mirror.find_page_by_path("ENG", confluence_id)

    page
    |> Ecto.Changeset.change(subtype: "live")
    |> ConfluencePhxMirror.Repo.update!()
  end

  test "the document says which language the site is written in", %{conn: conn} do
    # What the site said is read once, at boot, and kept in memory; a test
    # finds it where the application would.
    ConfluencePhxMirror.SiteSettings.load()

    html = conn |> get(~p"/") |> html_response(200)

    assert html =~ ~s(lang="en-GB")
  end

  test "the tab shows the site's own mark", %{conn: conn} do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_fragment()

    assert document |> LazyHTML.query(~s(link[rel="icon"])) |> LazyHTML.attribute("href") ==
             ["/favicon.ico"]
  end

  test "a mirror that lands on the space directory sends / there", %{conn: conn} do
    {:ok, _applied} = Settings.update(%{"site.landing_page" => "spaces"}, {:system, "test"})

    assert conn |> get(~p"/") |> redirected_to() == ~p"/spaces"
  end

  test "a page mirrored before emoticons were converted still shows them", %{conn: conn} do
    # The mirror stores the HTML it rendered at sync time. A body stored before
    # the renderer knew about emoticons still carries Confluence's own image,
    # which an anonymous reader cannot load; the page view converts it on the
    # way out, so no resync is needed for it to appear.
    space = space_fixture(%{key: "EMO", name: "Emoticons"})
    page = page_fixture(space, %{confluence_id: 9601, slug: "ship-it", title: "Ship it"})

    body = """
    <p>Ship it <img class="emoticon emoticon-tick" data-emoticon-name="tick" alt="(tick)"
                    src="https://dled.atlassian.net/wiki/images/icons/emoticons/check.png" /></p>
    """

    {:ok, _} = ConfluencePhxMirror.Mirror.update_rendered(page, %{body_export: body})

    html = conn |> get(~p"/spaces/EMO/pages/9601/ship-it") |> html_response(200)

    assert html =~ "Ship it ✅"
    refute html =~ "images/icons/emoticons/check.png"
  end

  test "a deep page collapses its breadcrumb into an ellipsis dropdown", %{conn: conn} do
    html = conn |> get("/spaces/ENG/pages/1205/Emergency+Revocation") |> html_response(200)

    assert html =~ "Emergency Revocation"
    assert html =~ "Certificate Rotation"
    # Five levels sit between the space's home page — which the space crumb
    # already represents, so it is not repeated — and the immediate parent.
    assert html =~ "Show 5 hidden levels"
    assert html =~ "Networking"
  end

  test "a shallow page keeps every breadcrumb inline", %{conn: conn} do
    html = conn |> get("/spaces/ENG/pages/1002/Architecture+Overview") |> html_response(200)

    assert html =~ "Getting Started"
    refute html =~ "hidden levels"
  end

  test "page timestamps reach the browser as UTC, ready for its own clock", %{conn: conn} do
    space = space_fixture(%{key: "CLOCK", name: "Clock Testimonies"})

    page_fixture(space, %{
      confluence_id: 9501,
      slug: "clocks",
      external_updated_at: ~U[2026-10-21 09:30:00Z]
    })

    html = conn |> get(~p"/spaces/CLOCK/pages/9501/clocks") |> html_response(200)

    assert html =~
             ~r/<time[^>]*datetime="2026-10-21T09:30:00Z"[^>]*data-local-time="datetime"[^>]*title="21 Oct 2026, 09:30 UTC"/

    # "Updated 3 hours ago" keeps its words; only the tooltip takes the instant.
    assert html =~ ~s(data-local-title)
  end

  test "a page named like its space keeps its own crumb", %{conn: conn} do
    space = space_fixture(%{key: "GLOSS", name: "Glossary", homepage_confluence_id: 7001})

    page_fixture(space, %{confluence_id: 7001, title: "Glossary", slug: "glossary"})

    page_fixture(space, %{
      confluence_id: 7002,
      title: "Glossary",
      slug: "glossary-2",
      ancestors: [7001]
    })

    page_fixture(space, %{
      confluence_id: 7003,
      title: "Terms",
      slug: "terms",
      ancestors: [7001, 7002]
    })

    html = conn |> get(~p"/spaces/GLOSS/pages/7003/terms") |> html_response(200)

    # 7001 is the space's home page, so the space crumb stands for it; 7002 only
    # shares the space's name, so the trail must still name it.
    assert html =~ ~s(href="/spaces/GLOSS/pages/7002/glossary-2")
  end

  test "reader pages only allow scripts from the mirror itself", %{conn: conn} do
    conn = get(conn, ~p"/")

    [policy] = get_resp_header(conn, "content-security-policy")
    assert policy =~ "script-src 'self'"
    assert policy =~ "connect-src 'self' ws: wss:"
    assert policy =~ "form-action 'self';"
    assert policy =~ "frame-ancestors 'none'"
    refute policy =~ "'unsafe-eval'"
  end

  test "GET a page renders macro markup, labels and the original link", %{conn: conn} do
    html = conn |> get("/spaces/ENG/pages/1002/Architecture+Overview") |> html_response(200)

    assert html =~ "Architecture Overview"
    assert html =~ "confluence-content"
    assert html =~ "View original"
    assert html =~ "/labels/architecture"
    assert html =~ ~s(href="/attachments/ENG/1002/9001/diagram.svg")
  end

  test "a page whose body a sync has not reached yet says so", %{conn: conn} do
    space = space_fixture(%{key: "PENDING"})
    page_fixture(space, %{confluence_id: 9101, title: "Half imported", slug: "half-imported"})

    html = conn |> get(~p"/spaces/PENDING/pages/9101/half-imported") |> html_response(200)

    assert html =~ ~s(id="body-pending")
    assert html =~ "Body not mirrored yet"
    refute html =~ "confluence-content"
  end

  test "a page whose body arrived shows it without the pending notice", %{conn: conn} do
    space = space_fixture(%{key: "LANDED"})

    page_fixture(space, %{
      confluence_id: 9102,
      title: "Wholly imported",
      slug: "wholly-imported",
      body_export: "<p>Arrived</p>"
    })

    html = conn |> get(~p"/spaces/LANDED/pages/9102/wholly-imported") |> html_response(200)

    assert html =~ "confluence-content"
    assert html =~ "Arrived"
    refute html =~ "Body not mirrored yet"
  end

  test "a stale slug redirects to the canonical page URL", %{conn: conn} do
    conn = get(conn, ~p"/spaces/ENG/pages/1002/old-name")
    assert redirected_to(conn) == "/spaces/ENG/pages/1002/Architecture+Overview"
  end

  describe "Confluence's own URL shape" do
    test "a plus-separated title is the canonical URL, not a redirect", %{conn: conn} do
      space = space_fixture(%{key: "LOAD013"})

      page =
        page_fixture(space, %{
          title: "API /v2: changelog? (draft) #2",
          slug: "API+v2+changelog+draft+2"
        })

      html =
        conn
        |> get("/spaces/LOAD013/pages/#{page.confluence_id}/API+v2+changelog+draft+2")
        |> html_response(200)

      assert html =~ "API /v2: changelog? (draft) #2"
    end

    test "a title with nothing slug-worthy is served by id alone", %{conn: conn} do
      space = space_fixture(%{key: "MFS"})
      page = page_fixture(space, %{title: "Обзор проекта", slug: ""})

      html = conn |> get("/spaces/MFS/pages/#{page.confluence_id}") |> html_response(200)

      assert html =~ "Обзор проекта"
    end

    test "that page still redirects a title-ish segment to the id-only URL", %{conn: conn} do
      space = space_fixture(%{key: "MFS"})
      page = page_fixture(space, %{title: "Обзор проекта", slug: ""})

      conn = get(conn, "/spaces/MFS/pages/#{page.confluence_id}/Обзор+проекта")

      assert redirected_to(conn) == "/spaces/MFS/pages/#{page.confluence_id}"
    end

    test "a space-encoded title resolves to the same page", %{conn: conn} do
      space = space_fixture(%{key: "LOAD013"})
      page = page_fixture(space, %{title: "LOAD01 Page 1044", slug: "LOAD01+Page+1044"})

      assert conn
             |> get("/spaces/LOAD013/pages/#{page.confluence_id}/LOAD01%20Page%201044")
             |> html_response(200) =~ "LOAD01 Page 1044"
    end
  end

  test "unknown pages return 404", %{conn: conn} do
    body = conn |> get(~p"/spaces/ENG/pages/999999/missing") |> html_response(404)
    assert body =~ "That content is not mirrored"
  end

  test "a blog post renders under the space blog URL", %{conn: conn} do
    html = conn |> get("/spaces/PROD/blog/2001/Release+2+0") |> html_response(200)

    assert html =~ "Release 2.0"
    assert html =~ "Blog post"
    assert html =~ ~s(href="/spaces/PROD/blog")
  end

  test "a stale blog slug redirects to the canonical blog URL", %{conn: conn} do
    conn = get(conn, ~p"/spaces/PROD/blog/2001/old-release-notes")

    assert redirected_to(conn) == "/spaces/PROD/blog/2001/Release+2+0"
  end

  test "a page names its version in an etag, and is always answered with its body", %{conn: conn} do
    conn = get(conn, "/spaces/ENG/pages/1002/Architecture+Overview")
    assert [etag] = get_resp_header(conn, "etag")
    assert get_resp_header(conn, "cache-control") == ["private, max-age=0, must-revalidate"]

    # Not a 304. An empty 304 is only useful to a client that certainly has the
    # body; the window that loads this page lost the cached body to macOS's
    # cache trimming, was told "not modified", and navigated again — 194 times in
    # six seconds, until the reader's rate limit answered 429.
    again =
      conn
      |> recycle()
      |> put_req_header("if-none-match", etag)
      |> get("/spaces/ENG/pages/1002/Architecture+Overview")

    assert again.status == 200
    assert get_resp_header(again, "etag") == [etag]
    assert html_response(again, 200) =~ "Architecture Overview"
  end

  test "a copy drawn in one variant is not handed back to another", %{conn: conn} do
    light =
      conn
      |> put_req_cookie("mirror_theme", "light")
      |> get("/spaces/ENG/pages/1002/Architecture+Overview")

    assert [etag] = get_resp_header(light, "etag")

    # The palette is painted on `<html>`, so a copy drawn for one variant is not
    # the page another reader asked for: the tag names the variant, and a page
    # that switched palette is drawn again rather than revalidated.
    dark =
      light
      |> recycle()
      |> put_req_cookie("mirror_theme", "dark")
      |> put_req_header("if-none-match", etag)
      |> get("/spaces/ENG/pages/1002/Architecture+Overview")

    assert dark.status == 200
    assert html_response(dark, 200) =~ ~s(data-variant="dark")
    refute get_resp_header(dark, "etag") == [etag]
  end

  test "a notice is said once and never handed back by a cache", %{conn: conn} do
    conn = conn |> log_in_admin() |> post("/spaces/ENG/pages/1002/resync")
    assert redirected_to(conn) == "/spaces/ENG/pages/1002/Architecture+Overview"

    notice = conn |> recycle() |> get("/spaces/ENG/pages/1002/Architecture+Overview")
    assert html_response(notice, 200) =~ "Re-reading"
    assert get_resp_header(notice, "cache-control") == ["private, no-store"]
    assert get_resp_header(notice, "etag") == []

    # A browser that kept that copy and asks whether it is still good must not be
    # told "yes": the answer is the page, without the notice.
    after_notice =
      notice
      |> recycle()
      |> put_req_header("if-none-match", ~s("1002-1-page-admin-0"))
      |> get("/spaces/ENG/pages/1002/Architecture+Overview")

    assert after_notice.status == 200
    refute html_response(after_notice, 200) =~ "Re-reading"
  end

  test "a page is not served from the blog URL", %{conn: conn} do
    body = conn |> get("/spaces/ENG/blog/1002/Architecture+Overview") |> html_response(404)
    assert body =~ "That blog post is not mirrored"
  end

  test "a blog post opens at its own address, and a stale slug forwards to it", %{conn: conn} do
    space = space_fixture(%{key: "POSTS", name: "Release Notes"})
    post = page_fixture(space, %{title: "Release 2.0", type: "blogpost", slug: "Release+2+0"})
    path = "/spaces/POSTS/blog/#{post.confluence_id}"

    assert conn |> get("#{path}/Release+2+0") |> html_response(200) =~ "Release 2.0"

    assert conn |> get("#{path}/Release+1+0") |> redirected_to() == "#{path}/Release+2+0"
  end

  test "recently updated lists the newest content first, a window at a time", %{conn: conn} do
    html = conn |> get(~p"/recent") |> html_response(200)

    assert html =~ "Recently updated"
    assert html =~ "Architecture Overview"
    assert html =~ "Showing 1–25 · more results"

    second = conn |> get(~p"/recent?offset=25") |> html_response(200)

    assert second =~ "Release 2.0"
    assert second =~ "Showing 26–"
  end

  test "a change in the feed says what happened, where, and to whose page", %{conn: conn} do
    space = space_fixture(%{key: "FRESH", name: "Freshness Lab"})

    first_draft =
      page_fixture(space, %{
        confluence_id: 96_001,
        title: "First draft",
        version_number: 1,
        author_name: "Ada",
        body_text: "How the revocation list is built,\n\nand who signs it.",
        external_updated_at: ~U[2026-10-23 10:00:00Z]
      })

    revised =
      page_fixture(space, %{
        confluence_id: 96_002,
        title: "Second draft",
        version_number: 3,
        author_name: "Grace",
        external_updated_at: ~U[2026-10-23 09:00:00Z]
      })

    document = conn |> get(~p"/recent") |> html_response(200) |> LazyHTML.from_fragment()

    changes = row_text(document, first_draft)
    assert changes =~ "First draft"
    assert changes =~ "Freshness Lab"
    assert changes =~ "Ada"
    # A title says what a page is called; the row has width to spare for what it
    # says, with a paragraph's line breaks flattened into the one line.
    assert changes =~ "How the revocation list is built, and who signs it."

    hrefs = row(document, first_draft) |> LazyHTML.query("a") |> LazyHTML.attribute("href")
    assert [href] = hrefs
    assert href =~ "/spaces/FRESH/pages/96001"

    # Confluence counts versions: a page still at its first one was written,
    # not edited, and the feed is the one place that can say so.
    assert changes =~ "new"
    refute row_text(document, revised) =~ "new"
  end

  test "a long page is quoted in the feed, not copied into it", %{conn: conn} do
    space = space_fixture(%{key: "LONG", name: "Long Reads"})

    page =
      page_fixture(space, %{
        confluence_id: 96_010,
        title: "A very long read",
        body_text: String.duplicate("prose ", 500),
        external_updated_at: ~U[2026-10-23 12:00:00Z]
      })

    document = conn |> get(~p"/recent") |> html_response(200) |> LazyHTML.from_fragment()

    quoted = row_text(document, page)
    assert quoted =~ "prose prose"
    # The cut is shown as a cut: a row that stopped mid-sentence without saying
    # so would read as the author's own ending.
    assert quoted =~ "…"
  end

  defp row(document, page) do
    document |> LazyHTML.query("#recent-page-#{page.id}")
  end

  defp row_text(document, page) do
    document |> row(page) |> LazyHTML.text()
  end

  # The watch panel asks after the page and after its space, and the two answers
  # decide different halves of it: a reader watching one is not watching the
  # other. Both are about the reader rather than about the page, so the answer a
  # request carries does not contain them — it draws the controls, disabled, and
  # the socket fills them in. `WatchLiveTest` is the connected side of the story;
  # what is pinned here is that the answer claims nothing.
  describe "the watch panel" do
    setup %{conn: conn} do
      {:ok, page} = ConfluencePhxMirror.Mirror.find_page(1002)
      reader = user_fixture()
      path = "/spaces/ENG/pages/1002/Architecture+Overview"

      %{conn: conn, page: page, reader: reader, path: path}
    end

    test "the answer offers both controls, disabled, and says neither way", ctx do
      {:ok, _} = ConfluencePhxMirror.Notifications.subscribe(ctx.reader, "page", ctx.page.id)

      document = watch_panel(ctx)

      assert control(document, "watch-page") == "Watch this page"
      assert control(document, "watch-space") == "Watch all of ENG"
      refute document |> LazyHTML.text() =~ "Stop watching"
      refute note?(document, "#watch-space-note")
      assert disabled?(document, "watch-page")
      assert disabled?(document, "watch-space")
    end

    defp watch_panel(ctx) do
      ctx.conn
      |> init_test_session(%{user_id: ctx.reader.id})
      |> get(ctx.path)
      |> html_response(200)
      |> LazyHTML.from_document()
    end

    defp control(document, id) do
      document |> LazyHTML.query("##{id}") |> LazyHTML.text() |> String.trim()
    end

    defp disabled?(document, id) do
      document |> LazyHTML.query("##{id}") |> LazyHTML.attribute("disabled") |> Enum.any?()
    end

    defp note?(document, selector), do: not Enum.empty?(LazyHTML.query(document, selector))
  end
end
