defmodule ConfluencePhxMirrorWeb.PageController do
  @moduledoc """
  Reader-facing pages: home, space, page, labels and about.

  Pages are ordinary controller actions (no LiveView) because they are
  read-only, cacheable and must work without JavaScript.
  """

  use ConfluencePhxMirrorWeb, :controller

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Authorization
  alias ConfluencePhxMirror.Catalog
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.Page
  alias ConfluencePhxMirror.Mirror.URLs
  alias ConfluencePhxMirror.Publishing
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.Emoticons
  alias ConfluencePhxMirror.Sync.PageWorker
  alias ConfluencePhxMirror.Webhooks
  alias ConfluencePhxMirrorWeb.NotFound
  alias ConfluencePhxMirrorWeb.PageHTML

  # The directory is `/spaces`, which pages in the database. The home page shows
  # a window of it: a mirror with a thousand spaces would otherwise send a
  # thousand cards with every visit.
  @space_cards 12
  @label_cards 14
  @list_page 25
  # The home page shows a window of what changed, not the feed: "see all" is
  # one click away, and the query behind the window is the same paged one.
  @recent_changes 8

  def home(conn, _params) do
    if Settings.landing_page() == "spaces" do
      redirect(conn, to: ~p"/spaces")
    else
      render_home(conn)
    end
  end

  defp render_home(conn) do
    spaces = readable_spaces(conn)
    %{items: changes} = Catalog.recent(scope(conn), limit: @recent_changes)

    render(conn, :home,
      page_title: "Home",
      spaces: Enum.take(spaces, @space_cards),
      space_total: length(spaces),
      recent_pages: changes,
      labels: Catalog.label_counts(scope(conn), limit: @label_cards),
      stats: Mirror.stats(),
      identities?: Publishing.identities?(scope(conn)),
      last_webhook: List.first(Webhooks.recent(1))
    )
  end

  def show(conn, %{"space_key" => space_key, "id" => id, "slug" => slug}) do
    with {id, ""} <- Integer.parse(id),
         {:ok, page} <- Mirror.find_page_by_path(space_key, id),
         true <- readable?(conn, page) do
      if Page.slug_match?(page, slug) do
        render_page(conn, page)
      else
        redirect(conn, to: URLs.page_path(page.space.key, page.confluence_id, page.slug))
      end
    else
      _ -> NotFound.call(conn, "That page is not mirrored.")
    end
  end

  # A page whose title has nothing slug-worthy — a Cyrillic or CJK title — is
  # served by id alone, exactly as Confluence serves it. It must render here
  # rather than redirect to itself.
  def show(conn, %{"space_key" => space_key, "id" => id}) do
    with {id, ""} <- Integer.parse(id),
         {:ok, page} <- Mirror.find_page_by_path(space_key, id),
         true <- readable?(conn, page) do
      if Page.slug_match?(page, "") do
        render_page(conn, page)
      else
        redirect(conn, to: URLs.page_path(page.space.key, page.confluence_id, page.slug))
      end
    else
      _ -> NotFound.call(conn, "That page is not mirrored.")
    end
  end

  @doc """
  Reads one mirrored page from Confluence now, on an administrator's request.

  Everything that hangs off a page — its attachments, its comments, its labels
  and its permissions — is fetched while the page itself is read, so one page
  sync refreshes all of it. This is the plain press: a page whose copy is fresh
  and whose version did not move is left alone, exactly as the schedule leaves
  it. `resync/2` is the same press with `force`. Either way the read happens in
  the background: the reader gets the page back immediately and the sync queue
  reports the outcome.
  """
  def sync(conn, %{"space_key" => space_key, "id" => id} = params),
    do: enqueue(conn, space_key, id, false, identities(params))

  @doc """
  Re-reads one mirrored page from Confluence, its attachments and its comments,
  even where the site says nothing moved.
  """
  def resync(conn, %{"space_key" => space_key, "id" => id} = params),
    do: enqueue(conn, space_key, id, true, identities(params))

  # A press may be asked for the content only: the page and its files, with
  # nothing read about the people who wrote it. It is the caret's second entry,
  # and it travels as a query the two presses share.
  defp identities(%{"identities" => "skip"}), do: :skip
  defp identities(_params), do: :sync

  defp enqueue(conn, space_key, id, force?, identities) do
    with {id, ""} <- Integer.parse(id),
         {:ok, page} <- Mirror.find_page_by_path(space_key, id),
         true <- may_ask?(conn, page) do
      enqueue_page(conn, page, force?, identities)
    else
      # A reader who may not ask learns nothing a stranger would not: the answer
      # is the one an unknown page gets.
      _ -> NotFound.call(conn, "That page is not mirrored.")
    end
  end

  defp may_ask?(conn, page) do
    Scope.admin?(scope(conn)) and readable?(conn, page)
  end

  defp enqueue_page(conn, page, force?, identities) do
    # `force` is what a live doc's floor must not swallow: pressing the forced
    # press is a person saying the copy in front of them is too old to wait.
    args = %{
      "confluence_id" => page.confluence_id,
      "force" => force?,
      "trigger" => "the page view, by #{conn.assigns.current_user.email}"
    }

    Sync.enqueue(PageWorker, with_identities(args, identities))

    conn
    |> put_flash(
      :info,
      "#{pressing(force?)} “#{page.title}”, its attachments and its comments" <>
        if(identities == :skip, do: " — and nobody's membership.", else: ".")
    )
    |> redirect(to: URLs.content_path(page.space.key, page))
  end

  # Only a run that was asked for it carries the flag: an ordinary press keeps
  # the job args every other producer of a page job writes.
  defp with_identities(args, :skip), do: Map.put(args, "identities", "skip")
  defp with_identities(args, _sync), do: args

  defp pressing(true), do: "Re-reading"
  defp pressing(false), do: "Reading"

  def blog_post(conn, %{"key" => space_key, "id" => id} = params) do
    with {id, ""} <- Integer.parse(id),
         {:ok, page} <- Mirror.find_page_by_path(space_key, id),
         true <- page.type == "blogpost",
         true <- readable?(conn, page) do
      open_blog_post(conn, page, params["slug"] || "")
    else
      _ -> NotFound.call(conn, "That blog post is not mirrored.")
    end
  end

  # The address is the post's own slug; anything else forwards to it, so a
  # renamed post keeps one URL and every older link still lands.
  defp open_blog_post(conn, page, slug) do
    if Page.slug_match?(page, slug) do
      render_page(conn, page, :blog)
    else
      redirect(conn, to: URLs.blog_post_path(page.space.key, page.confluence_id, page.slug))
    end
  end

  # The list queries are paged in the database: the mirror answers "the next
  # twenty-five" instead of loading every page and slicing the list in memory.
  def recent(conn, params) do
    offset = offset(params)
    %{items: pages, more?: more?} = Catalog.recent(scope(conn), limit: @list_page, offset: offset)

    render(conn, :recent,
      page_title: "Recently updated",
      pages: pages,
      offset: offset,
      more?: more?
    )
  end

  def label(conn, %{"name" => name} = params) do
    offset = offset(params)

    %{items: pages, more?: more?} =
      Catalog.pages_with_label(scope(conn), name, limit: @list_page, offset: offset)

    render(conn, :label,
      page_title: "Label: #{name}",
      label: name,
      pages: pages,
      offset: offset,
      more?: more?
    )
  end

  def about(conn, _params) do
    render(conn, :about,
      page_title: "About",
      stats: Mirror.stats(),
      webhook_secret_configured:
        is_binary(Application.get_env(:confluence_phx_mirror, :webhooks, [])[:secret])
    )
  end

  @doc """
  One mirrored page, whole: the page itself, its rail and its sidebar.

  Public because a page is not only reached by its own URL: `/spaces/:key` is a
  space's landing page, and when the space has a home page this reader may open
  that is the page it renders — the same screen, answered in one request
  instead of a redirect followed by a second request for the same bytes. See
  `ConfluencePhxMirrorWeb.SpaceController.show/2`.

  A mirrored page names its version in an ETag, so a reader who already has it is
  not sent the bytes again.

  It is never answered with a 304. An empty 304 is only useful to a client that
  certainly has the body, and a document that is *navigated to* is exactly where
  that is not safe: the window loads this page, macOS trims the webview's disk
  cache, the conditional request is answered "not modified" while the body the
  client should have drawn is gone, and the webview navigates again — measured
  at one request every 32 ms, 194 of them, until the reader's own rate limit
  answered 429 and the window died. A 304 belongs to a resource (an attachment,
  an API answer, a stylesheet); a document is answered with its body.
  """
  # The page body is Confluence's export_view after Sync.Renderer sanitised it
  # (scripts, event handlers, javascript: URLs removed) when the page was
  # mirrored; rendering it raw is the whole point of the mirror.
  # sobelow_skip ["XSS.Raw"]
  def render_page(conn, page, kind \\ :page) do
    if one_time_notice?(conn) do
      # A flash is said once, so the copy that says it is not the page: it gets
      # no ETag and no cache at all. With one, a reload revalidates, the server
      # answers 304 to a tag that describes the *page*, and the browser puts its
      # stored body back — notice and all — so "re-read this page" reappears on
      # every reload of a page nobody re-read.
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> do_render_page(page, kind)
    else
      conn
      |> put_reader_cache(page_etag(conn, page, kind))
      |> do_render_page(page, kind)
    end
  end

  defp one_time_notice?(conn) do
    conn.assigns
    |> Map.get(:flash, %{})
    |> Enum.any?(fn {_kind, message} -> not is_nil(message) end)
  end

  # A mirrored page only changes when the sync rewrites it, so a reader who
  # already has it can be answered with an empty 304 instead of a re-render.
  # A page carries an administrator-only action and a tree of only the pages
  # this reader may open, so the tag names the viewer as well as the version: a
  # cached copy is only ever offered back to the viewer it was rendered for.
  # Three shapes are drawn from one row — an administrator's, a reader's, and the
  # one a stranger gets, which names nobody — and each needs its own tag.
  defp page_etag(conn, page, kind) do
    viewer =
      cond do
        Scope.admin?(scope(conn)) -> "admin"
        Publishing.identities?(scope(conn)) -> "reader"
        true -> "anonymous"
      end

    # The variant is part of the tag: the palette is painted on `<html>`, so a
    # copy drawn in one variant is not the copy this reader asked for — and
    # without it, switching the theme revalidated to a 304 and the browser kept
    # the old colours.
    variant = conn.assigns[:variant] || "system"

    ~s("#{page.confluence_id}-#{page.version_number}-#{kind}-#{viewer}-#{variant}-#{DateTime.to_unix(page.updated_at)}")
  end

  defp put_reader_cache(conn, etag) do
    conn
    |> put_resp_header("etag", etag)
    # `private`, never `public`: what this page says depends on who is reading
    # it — the action bar an administrator gets, the tree of the pages they may
    # open, the permission dialogs. A shared cache that stored one reader's copy
    # could hand it to the next.
    |> put_resp_header("cache-control", "private, max-age=0, must-revalidate")
  end

  # `page.body_export` is rendered raw on purpose — see `render_page/3`: Sync
  # sanitised it when the page was mirrored, and re-rendering it is the mirror's
  # whole job. sobelow cannot see across the function boundary.
  # sobelow_skip ["XSS.Raw"]
  defp do_render_page(conn, page, kind) do
    :telemetry.execute([:confluence_mirror, :page, :view], %{count: 1}, %{kind: kind})

    # A body mirrored before the renderer knew about emoticons still carries
    # Confluence's own emoticon images, which an anonymous reader cannot load.
    # Converting on the way out is what lets an existing mirror show them
    # without a resync; on a body the sync already converted it changes nothing.
    page = with_emoticons(page)
    space = page.space
    filter = readable_pages(conn)

    breadcrumbs =
      case kind do
        :page -> page |> Mirror.breadcrumbs(filter: filter) |> crumb_paths(space)
        :blog -> [space_crumb(space), %{title: "Blog", path: URLs.space_blog_path(space.key)}]
      end

    conn
    |> put_view(PageHTML)
    |> render(:show,
      page_title: page.title,
      page: page,
      kind: kind,
      space: space,
      tree: tree_for(scope(conn), space, page, kind),
      breadcrumbs: breadcrumbs,
      children: children_window(scope(conn), page),
      child_count: Mirror.count_children(page, filter: filter),
      attachments: Mirror.attachments(page),
      comments?: not Publishing.exclude_comments?(),
      comments: page |> Mirror.comments() |> Enum.map(&with_emoticons/1),
      # One answer for the whole page: a stranger may read a public page, and
      # then it names nobody — byline, comment authors, profiles, presence.
      identities?: Publishing.identities?(scope(conn)),
      backlinks: Mirror.backlinks(page, filter: filter),
      outgoing_links: Mirror.outgoing_links(page, filter: filter),
      admin?: Scope.admin?(scope(conn)),
      sync_path: URLs.page_sync_path(space.key, page.confluence_id),
      resync_path: URLs.page_resync_path(space.key, page.confluence_id)
    )
  end

  # A page's own lists name other pages: a backlink names the page that links
  # here, a crumb names an ancestor, an outgoing link names what this page
  # points at. None of them may name a page its reader cannot open, so the same
  # filter the sidebar uses is applied to each.
  defp readable_pages(conn), do: &Authorization.restrict_pages(&1, scope(conn))

  # The storage a page already carries is what tells its emoji shortcodes apart
  # from the same words in prose, so the view hands it to both passes.
  defp with_emoticons(%{body_export: body} = content) when is_binary(body) do
    storage = Map.get(content, :body_storage)
    %{content | body_export: body |> Emoticons.from_storage(storage) |> Emoticons.html()}
  end

  defp with_emoticons(content), do: content

  # A front page in a big space has hundreds of children, and a page that lists
  # them all is a page nobody scrolls: the view shows a window, the count says
  # how much is behind it, and the space's catalog pages through the rest.
  @child_window 10

  defp children_window(scope, page) do
    pages = Mirror.children(page, limit: @child_window)
    Authorization.readable_pages(scope, pages)
  end

  # The sidebar follows the reader: the trail to this page, its siblings and its
  # children, and nothing a reader may not open. A blog post is not part of the
  # page tree, so its view gets the space's roots instead.
  defp tree_for(scope, space, _page, :blog), do: Authorization.branch(scope, space.id)
  defp tree_for(scope, space, page, :page), do: Authorization.branch(scope, space.id, page)

  # A crumb keeps the identity it was built with — the space's home page id, a
  # page's Confluence id — because the breadcrumb component needs it to avoid
  # naming the same page twice; a path is all the template needs to link it.
  defp crumb_paths(crumbs, space), do: Enum.map(crumbs, &crumb_path(&1, space))

  defp crumb_path(%{kind: :space} = crumb, space),
    do: Map.put(crumb, :path, URLs.space_path(space.key))

  defp crumb_path(%{kind: :page} = crumb, space),
    do: Map.put(crumb, :path, URLs.page_path(space.key, crumb.confluence_id, crumb.slug))

  defp space_crumb(space) do
    %{
      title: space.name,
      path: URLs.space_path(space.key),
      homepage_confluence_id: space.homepage_confluence_id
    }
  end

  defp scope(conn), do: Scope.from_assigns(conn.assigns)

  defp readable?(conn, page), do: Authorization.can_read_page?(scope(conn), page)

  # The home rail is the same list as the space switcher, so it asks the same
  # question; a space the reader may not open is not advertised here either.
  defp readable_spaces(conn) do
    allowed = conn |> scope() |> Authorization.readable_spaces() |> MapSet.new(& &1.id)

    Enum.filter(Mirror.spaces_with_counts(), fn {space, _count} ->
      MapSet.member?(allowed, space.id)
    end)
  end

  defp offset(params) do
    case Integer.parse(to_string(params["offset"] || "0")) do
      {offset, ""} when offset > 0 -> offset
      _ -> 0
    end
  end
end
