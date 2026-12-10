defmodule ConfluencePhxMirrorWeb.SpaceController do
  @moduledoc """
  Confluence-style space browsing: a space's landing page and its overview.

  The space directory and the per-space catalogs (pages, blog, attachments) are
  `ConfluencePhxMirrorWeb.CatalogLive` because they are filtered and paged;
  what stays here is the landing page, the overview, one sidebar branch and the
  space icon.

  `/spaces/:key` is what a space card, a breadcrumb, the space switcher and a
  Confluence space link all point at, so it is answered in one request: the
  space's home page when it has one this reader may open, the overview when it
  has not. The overview also keeps its own URL, `/spaces/:key/overview`,
  mirroring Confluence's own shape for that tab.
  """

  use ConfluencePhxMirrorWeb, :controller

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Authorization
  alias ConfluencePhxMirror.Blobs.LocalStore
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.URLs
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SpaceWorker
  alias ConfluencePhxMirrorWeb.NotFound
  alias ConfluencePhxMirrorWeb.PageController

  # The overview is a front page, not the catalog: it shows a window of each
  # list and links to the screen that pages through the rest.
  @root_page_cards 6
  @label_chips 12

  @doc """
  The space's landing page: its home page, or the overview behind it.

  A space link is followed from the directory, a breadcrumb, a space card and
  Confluence itself, so it is rendered where it is asked for: a redirect to the
  page's own URL would cost a second request, with its own pipeline, for bytes
  this one already has. The page is drawn by `PageController.render_page/3`, so
  both URLs answer with the identical screen, ETag included.

  A home page this reader may not open is not their home, and a space without
  one still has something to show: both get the overview.
  """
  def show(conn, %{"key" => key}) do
    with_space(conn, key, fn conn, space ->
      case readable_home(conn, space) do
        nil -> render_overview(conn, space)
        page -> PageController.render_page(conn, page)
      end
    end)
  end

  # The space's own home page, when this reader may open it. Read by id rather
  # than through `Mirror.get_space_home/2`: that one answers with the fields a
  # card needs, and here the whole page is about to be drawn.
  defp readable_home(conn, space) do
    with id when is_integer(id) <- space.homepage_confluence_id,
         {:ok, page} <- Mirror.find_page_by_path(space.key, id),
         true <- Authorization.can_read_page?(scope(conn), page) do
      page
    else
      _no_readable_home -> nil
    end
  end

  def overview(conn, %{"key" => key}) do
    with_space(conn, key, &render_overview/2)
  end

  @doc """
  Reads one whole space from Confluence now, on an administrator's request.

  The listing is landed again and whatever the site moved is copied — the same
  work the schedule does for the space, done now. `resync/2` is this press with
  `force`, for the case where the copies themselves are suspected stale. The read
  happens in the background either way: the administrator gets the space back
  immediately and the sync queue reports the outcome.
  """
  def sync(conn, %{"key" => key} = params), do: enqueue(conn, key, false, identities(params))

  @doc """
  Re-reads one whole space from Confluence, every page of it, changed or not.

  A forced refresh is its pages, their attachments and comments, and who may read
  them — everything the scheduled sync does for the space, with the version check
  left out: the copies are read again even when the site says they did not move.
  """
  def resync(conn, %{"key" => key} = params), do: enqueue(conn, key, true, identities(params))

  # A press may be asked for the content only: the space's pages and files, with
  # nothing read about the people who wrote them.
  defp identities(%{"identities" => "skip"}), do: :skip
  defp identities(_params), do: :sync

  defp enqueue(conn, key, force?, identities) do
    with_space(conn, key, fn conn, space ->
      # A reader who may not ask learns nothing a stranger would not: the answer
      # is the one an unknown space gets.
      if Scope.admin?(scope(conn)) do
        enqueue_space(conn, space, force?, identities)
      else
        NotFound.call(conn, "Space #{key} is not mirrored.")
      end
    end)
  end

  defp enqueue_space(conn, space, force?, identities) do
    args = %{
      "space_key" => space.key,
      # Landing the listing again is what a plain run does; a resync is a person
      # saying the copies themselves are stale, so every page is read again even
      # when the site did not move its version.
      "force" => force?,
      "trigger" => "the space view, by #{conn.assigns.current_user.email}"
    }

    Sync.enqueue(SpaceWorker, with_identities(args, identities))

    conn
    |> put_flash(
      :info,
      "#{pressing(force?)} #{space.name} from Confluence" <>
        if(identities == :skip, do: " — and nobody's membership.", else: ".")
    )
    |> redirect(to: URLs.space_path(space.key))
  end

  # Only a run that was asked for it carries the flag.
  defp with_identities(args, :skip), do: Map.put(args, "identities", "skip")
  defp with_identities(args, _sync), do: args

  defp pressing(true), do: "Re-reading"
  defp pressing(false), do: "Reading"

  @doc """
  One sidebar node's children, as the `<li>`s the tree draws.

  The sidebar is collapsed except for the trail to the page being read, so this
  is how a branch opens: one request per branch a reader actually expands, and
  never the whole space. Rows the reader may not open are not in the answer.
  """
  def tree(conn, %{"key" => key, "page_id" => page_id}) do
    with_space(conn, key, fn conn, space ->
      with {id, ""} <- Integer.parse(page_id),
           {:ok, page} <- Mirror.find_page_by_local_id(id),
           true <- page.space_id == space.id do
        nodes =
          space.id
          |> Mirror.tree_children(page, filter: &Authorization.restrict_pages(&1, scope(conn)))
          |> Enum.map(&%{page: &1, children: []})

        conn
        |> put_root_layout(false)
        |> put_resp_content_type("text/html")
        |> render(:tree, nodes: nodes, space_key: space.key, layout: false)
      else
        _not_here -> NotFound.call(conn, "No such page in #{space.key}.")
      end
    end)
  end

  @doc """
  Serves the space icon from the blob store.

  The icon says which space a row is about, so it is content: a reader who may
  not read the space does not get its picture either. Both answers are the same
  404 — an image is not a page, and a picture would tell a reader the space
  exists.
  """
  # The path comes from Blobs.Store, whose keys are sanitised segments under the
  # blob root; space_controller_test covers the traversal attempt.
  # sobelow_skip ["Traversal.SendFile"]
  def icon(conn, %{"key" => key}) do
    with {:ok, space} <- readable_space(conn, key),
         {:ok, path} <- icon_path(space) do
      conn
      |> put_resp_header("content-type", space.icon_media_type || "application/octet-stream")
      |> put_resp_header("cache-control", "private, max-age=86400")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-security-policy", "default-src 'none'")
      |> put_space_etag(space)
      |> send_file(200, path)
    else
      _missing ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, "This space has no icon.")
    end
  end

  defp readable_space(conn, key) do
    with {:ok, space} <- Mirror.find_space(key),
         true <- Authorization.can_read_space?(scope(conn), space) do
      {:ok, space}
    end
  end

  defp icon_path(%{icon_blob_key: nil}), do: {:error, :no_icon}

  defp icon_path(%{icon_blob_key: blob_key}) do
    path = LocalStore.absolute_path(blob_key)
    if File.regular?(path), do: {:ok, path}, else: {:error, :missing_blob}
  rescue
    ArgumentError -> {:error, :invalid_key}
  end

  defp put_space_etag(conn, %{icon_sha256: sha}) when is_binary(sha) do
    put_resp_header(conn, "etag", ~s("#{sha}"))
  end

  defp put_space_etag(conn, _space), do: conn

  defp render_overview(conn, space) do
    # Every list on this page names pages, so every list asks the same question
    # the page itself would: a reader who may see the space still may not see a
    # page in it, and a card, a rail entry or a count that said otherwise would
    # be telling them about content they cannot open.
    filter = readable_pages(conn)

    render(conn, :show,
      page_title: space.name,
      active: :overview,
      space: space,
      tree: Authorization.branch(scope(conn), space.id),
      home: Mirror.get_space_home(space, filter: filter),
      root_pages: Mirror.root_pages(space.id, limit: @root_page_cards, filter: filter),
      recent_pages: Mirror.recent_pages_for_space(space, 6, filter: filter),
      posts: Mirror.blog_posts(space.id, 3, filter: filter),
      labels:
        Mirror.labels_in_space(space.id, limit: @label_chips, order: :popular, filter: filter),
      attachment_count: Mirror.count_attachments_in_space(space.id, filter: filter),
      grants: space_grants(conn, space),
      admin?: Scope.admin?(scope(conn))
    )
  end

  defp readable_pages(conn), do: &Authorization.restrict_pages(&1, scope(conn))

  # Who may read a space is administrative information: the sync mirrors it from
  # Confluence, and an administrator is the one who needs to see whether the
  # mirror agrees with the site.
  defp space_grants(conn, space) do
    if Scope.admin?(scope(conn)), do: Mirror.space_grants(space)
  end

  defp with_space(conn, key, fun) do
    case Mirror.find_space(key) do
      {:ok, space} ->
        if Authorization.can_read_space?(scope(conn), space) do
          fun.(conn, space)
        else
          NotFound.call(conn, "Space #{key} is not mirrored.")
        end

      {:error, :not_found} ->
        NotFound.call(conn, "Space #{key} is not mirrored.")
    end
  end

  defp scope(conn), do: Scope.from_assigns(conn.assigns)
end
