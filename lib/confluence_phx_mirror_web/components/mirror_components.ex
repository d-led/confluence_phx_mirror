defmodule ConfluencePhxMirrorWeb.MirrorComponents do
  @moduledoc """
  UI building blocks specific to the Confluence domain: page trees,
  breadcrumbs, labels, page metadata, attachments and comments.
  """

  use ConfluencePhxMirrorWeb, :html

  import ConfluencePhxMirrorWeb.UIComponents

  alias ConfluencePhxMirror.Confluence.WebAddress
  alias ConfluencePhxMirror.Mirror.URLs
  alias ConfluencePhxMirror.Publishing
  alias ConfluencePhxMirror.Sites
  alias ConfluencePhxMirrorWeb.Time

  @doc """
  Breadcrumb trail from the space to the current page.

  Deep trails collapse in the middle: the root and the current page always stay
  visible, the immediate parent stays visible, and everything between moves
  into an ellipsis dropdown on narrow viewports while the full trail is shown
  inline from `lg` up. It is pure CSS (`<details>` + breakpoints), so the
  breadcrumb costs no JavaScript and survives without hydration.
  """
  attr :items, :list, required: true, doc: "list of %{title, path}, root first"
  attr :current, :string, default: nil

  def breadcrumbs(assigns) do
    items = trail(assigns.items, assigns.current)
    {head, middle, parent} = split_trail(items)

    assigns =
      assign(assigns,
        head: head,
        middle: middle,
        parent: parent,
        collapse?: length(middle) > 1
      )

    ~H"""
    <nav
      class="flex min-w-0 items-center gap-1 text-xs text-base-content/70"
      aria-label="Breadcrumb"
    >
      <.link href={~p"/"} class="rounded p-0.5 hover:text-primary" aria-label="Home">
        <.icon name="hero-home" class="size-3.5" />
      </.link>

      <span :if={@head} class="flex min-w-0 items-center gap-1">
        <.icon name="hero-chevron-right" class="size-3 shrink-0 opacity-40" />
        <.crumb item={@head} />
      </span>

      <span
        :if={@middle != [] and not @collapse?}
        class="flex min-w-0 items-center gap-1"
      >
        <span :for={item <- @middle} class="flex min-w-0 items-center gap-1">
          <.icon name="hero-chevron-right" class="size-3 shrink-0 opacity-40" />
          <.crumb item={item} />
        </span>
      </span>

      <%= if @collapse? do %>
        <span class="flex items-center gap-1 lg:hidden">
          <.icon name="hero-chevron-right" class="size-3 shrink-0 opacity-40" />
          <details class="dropdown">
            <summary
              class="cursor-pointer list-none rounded px-1 py-0.5 leading-none hover:bg-base-200 hover:text-primary"
              aria-label={"Show #{length(@middle)} hidden levels"}
            >
              …
            </summary>
            <ul class="menu dropdown-content z-50 mt-2 w-64 rounded-box border border-base-300 bg-base-100 p-2 text-xs shadow-lg">
              <li :for={item <- @middle}>
                <.link href={item.path} class="truncate">{item.title}</.link>
              </li>
            </ul>
          </details>
        </span>

        <span class="hidden min-w-0 items-center gap-1 lg:flex">
          <span :for={item <- @middle} class="flex min-w-0 items-center gap-1">
            <.icon name="hero-chevron-right" class="size-3 shrink-0 opacity-40" />
            <.crumb item={item} />
          </span>
        </span>
      <% end %>

      <span :if={@parent} class="flex min-w-0 items-center gap-1">
        <.icon name="hero-chevron-right" class="size-3 shrink-0 opacity-40" />
        <.crumb item={@parent} />
      </span>

      <span :if={@current} class="flex min-w-0 items-center gap-1">
        <.icon name="hero-chevron-right" class="size-3 shrink-0 opacity-40" />
        <span class="max-w-[22rem] truncate font-medium text-base-content/80" aria-current="page">
          {@current}
        </span>
      </span>
    </nav>
    """
  end

  attr :item, :map, required: true

  defp crumb(assigns) do
    ~H"""
    <.link href={@item.path} class="max-w-[16rem] truncate rounded p-0.5 hover:text-primary">
      {@item.title}
    </.link>
    """
  end

  defp trail(items, current) do
    case items do
      [] ->
        []

      [space | rest] ->
        [space | Enum.reject(rest, &redundant?(&1, space, current))]
    end
  end

  # The space crumb already stands for the space's home page, so repeating that
  # page next to it would read "Engineering Handbook › Engineering Handbook".
  # The rule is the page's identity, not its title: a page that happens to share
  # the space's name keeps its own crumb.
  defp redundant?(item, space, current) do
    homepage = space[:homepage_confluence_id]

    item.title == current or (homepage && item[:confluence_id] == homepage)
  end

  # Root stays first, the immediate parent stays next to the current page, and
  # everything between is what can be collapsed.
  defp split_trail([]), do: {nil, [], nil}

  defp split_trail([head | rest]) do
    case Enum.split(rest, -1) do
      {middle, []} -> {head, middle, nil}
      {middle, [parent]} -> {head, middle, parent}
    end
  end

  @doc """
  Recursive page tree for the sidebar.

  The trail to the page the reader is on arrives expanded and everything else
  arrives closed; a chevron asks the mirror for one node's children
  (`/spaces/:key/tree/:page_id`) instead of the tree shipping the space.
  """
  attr :nodes, :list, required: true, doc: "list of %{page: page, children: [...]}"
  attr :space_key, :string, required: true
  attr :current, :any, default: nil
  attr :depth, :integer, default: 0

  def page_tree(assigns) do
    ~H"""
    <ul
      id={@depth == 0 && "page-tree"}
      data-tree-space={@space_key}
      class={[
        "menu menu-sm w-full gap-0.5 p-0",
        @depth > 0 && "ml-3 border-l border-base-300/70 pl-2"
      ]}
    >
      <.page_tree_items nodes={@nodes} space_key={@space_key} current={@current} depth={@depth} />
    </ul>
    <p :if={@nodes == [] and @depth == 0} class="px-2 py-3 text-xs text-base-content/70">
      No pages in this space yet.
    </p>
    """
  end

  attr :nodes, :list, required: true
  attr :space_key, :string, required: true
  attr :current, :any, default: nil
  attr :depth, :integer, default: 0

  # The items on their own: the tree wraps them in a list, and the endpoint that
  # expands one node returns exactly these `li`s to put inside it.
  def page_tree_items(assigns) do
    ~H"""
    <li :for={node <- @nodes}>
      <div class="flex items-center gap-0.5">
        <button
          :if={node.page.has_children}
          type="button"
          data-tree-toggle={node.page.id}
          aria-expanded={to_string(node.children != [])}
          aria-label={"Show child pages of #{node.page.title}"}
          title={"Child pages of #{node.page.title}"}
          class="group grid size-7 shrink-0 place-items-center rounded text-base-content/70 transition hover:bg-base-200 hover:text-base-content"
        >
          <.icon
            name="hero-chevron-right"
            class="size-4 transition-transform group-aria-expanded:rotate-90"
          />
        </button>
        <span :if={!node.page.has_children} class="size-7 shrink-0"></span>
        <.link
          href={URLs.content_path(@space_key, node.page)}
          aria-current={@current && @current.id == node.page.id && "page"}
          title={node.page.title}
          class={[
            "flex min-h-9 min-w-0 flex-1 items-center gap-2 rounded-md py-1.5 pr-2 text-[13px]",
            @current && @current.id == node.page.id && "bg-primary/5 font-semibold text-primary"
          ]}
        >
          <.icon
            name={if node.page.type == "blogpost", do: "hero-newspaper", else: "hero-document-text"}
            class="size-3.5 shrink-0 opacity-60"
          />
          <span class="truncate">{node.page.title}</span>
        </.link>
      </div>
      <%!-- Empty and hidden until the chevron asks for it; `data-tree-children`
      is the node whose children it holds. --%>
      <ul
        :if={node.page.has_children}
        data-tree-children={node.page.id}
        class={[
          "menu menu-sm w-full gap-0.5 p-0 ml-3 border-l border-base-300/70 pl-2",
          node.children == [] && "hidden"
        ]}
      >
        <.page_tree_items
          :if={node.children != []}
          nodes={node.children}
          space_key={@space_key}
          current={@current}
          depth={@depth + 1}
        />
      </ul>
    </li>
    """
  end

  @doc "Label chips linking to the label browser."
  attr :labels, :list, required: true
  attr :class, :any, default: nil

  def label_chips(assigns) do
    ~H"""
    <div :if={@labels != []} class={["flex flex-wrap items-center gap-1.5", @class]}>
      <a
        :for={label <- @labels}
        href={URLs.label_path(label)}
        class="badge badge-outline badge-sm gap-1 border-base-300 normal-case text-base-content/70 transition hover:border-primary hover:text-primary"
      >
        <.icon name="hero-tag" class="size-3" /> {label}
      </a>
    </div>
    """
  end

  @doc """
  What happened to a page in a feed of changes.

  Confluence counts versions, so a page still at version one was created and
  one past it was edited. "Created" and "updated 2 hours ago" tell a reader
  different things, so the feed says which.
  """
  def change_kind(%{version_number: version}) when is_integer(version) and version <= 1,
    do: "created"

  def change_kind(_page), do: "updated"

  # Confluence draws an author's name as the link to that person; the mirror drew
  # it as a word, even though `/people/:account_id` already answers for anybody
  # the bylines name. A byline the site left without an account is a word still.
  defp author_path(%{author_account_id: id}) when is_binary(id) and id != "",
    do: URLs.person_path(id)

  defp author_path(_page), do: nil

  # Where "View original" goes. A row's own address is written when the page is
  # read, so a workspace pointed at another address of the same wiki keeps the
  # old one until that page is read again — and a backlink that leaves for a site
  # this mirror does not mirror is wrong however fresh the row is. In that case
  # the site we do mirror plus the piece of identity both addresses share
  # (`/spaces/KEY/pages/ID`, which Confluence redirects to its canonical address)
  # is the answer, not a guess. A row that names this site is used as it stands,
  # since it may carry the site's own slug.
  defp original_url(page, space) do
    site = Sites.url()

    case WebAddress.origin(site) do
      "" ->
        page.external_url

      origin ->
        case WebAddress.origin(page.external_url) do
          ^origin -> page.external_url
          _other -> site_page_url(site, space, page)
        end
    end
  end

  defp site_page_url(site, space, page),
    do: "#{WebAddress.web_url(site)}/spaces/#{space.key}/pages/#{page.confluence_id}"

  @doc "Author, timestamps, version, labels and the backlink to Confluence."
  attr :page, :map, required: true

  attr :space, :map,
    required: true,
    doc: "the page's space: its key is the one piece of identity both addresses of a wiki share"

  attr :admin?, :boolean,
    default: false,
    doc: "an administrator sees the resync action; a reader never does"

  attr :identities?, :boolean,
    required: true,
    doc: "whether this reader may be shown who wrote the page"

  attr :resync_path, :string, default: nil

  attr :sync_path, :string,
    default: nil,
    doc: "the plain press: read the page again, copying what changed"

  slot :presence,
    doc: "drawn after the sync stamp; the page's readers, on screens too narrow for the rail"

  slot :downloads,
    doc:
      "the reader's own copies of the page, drawn beside its other presses so they are reachable on every width"

  slot :actions,
    doc:
      "an administrator's further presses, drawn after this page's own in the same row — the space-wide resync on a space's home page"

  def page_meta(assigns) do
    assigns =
      assigns
      |> assign(:byline, Publishing.byline(assigns.page.author_name, assigns.identities?))
      |> assign(:author_path, author_path(assigns.page))
      |> assign(:original_url, original_url(assigns.page, assigns.space))

    ~H"""
    <div
      id="page-meta"
      class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-2 text-xs text-base-content/70"
    >
      <span :if={@byline} id="page-byline" class="inline-flex items-center gap-1">
        <.icon name="hero-user-circle" class="size-3.5" />
        <%= if @author_path do %>
          <a href={@author_path} class="hover:text-primary hover:underline">{@byline}</a>
        <% else %>
          {@byline}
        <% end %>
      </span>
      <.local_time at={@page.external_updated_at} class="inline-flex items-center gap-1">
        <.icon name="hero-clock" class="size-3.5" /> Updated {Time.ago(@page.external_updated_at)}
      </.local_time>
      <span class="inline-flex items-center gap-1">
        <.icon name="hero-code-bracket" class="size-3.5" /> v{@page.version_number}
      </span>
      <.local_time at={@page.synced_at} class="inline-flex items-center gap-1">
        <.icon name="hero-arrow-path" class="size-3.5" /> Synced {Time.ago(@page.synced_at)}
      </.local_time>
      {render_slot(@presence)}
      {render_slot(@downloads)}
      <a
        :if={@original_url}
        href={@original_url}
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex items-center gap-1 font-medium text-primary hover:underline"
      >
        <.icon name="hero-arrow-top-right-on-square" class="size-3.5" /> View original
      </a>
      <%!-- An administrator can ask for a fresh read; a reader never sees the
      action, and the controller refuses it as well. The press is the plain one —
      copy what changed — and the forced re-read sits behind the caret, because it
      costs what the first sync cost. Neither asks a confirmation: a re-read
      replaces nothing a reader can lose, the worst it can do is queue the same
      page twice, and a dialog that warns about a safe action teaches people to
      dismiss dialogs that are not safe.

      One form, two submit addresses: the panel's button carries `formaction`, so
      the pair is two `btn`s in a `join` — which is what makes them read as one
      press — without nesting a form inside a form. --%>
      <form
        :if={@admin? and is_binary(@sync_path) and is_binary(@resync_path)}
        action={@sync_path}
        method="post"
        class="inline-flex"
      >
        <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
        <div class="join">
          <button
            type="submit"
            id="sync-page"
            class="btn btn-outline btn-xs join-item gap-1"
            title="Administrators only: read this page from Confluence again, copying what changed"
          >
            <.icon name="hero-arrow-path" class="size-3.5" /> Sync page
          </button>
          <.more_menu
            id="sync-page-more"
            label="More ways to read this page"
            note="Each entry says what it reads."
            caret_class="btn btn-outline btn-xs join-item"
          >
            <button
              type="submit"
              id="sync-page-content"
              formaction={@sync_path <> "?identities=skip"}
              class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
            >
              <.icon name="hero-document-arrow-down" class="mt-0.5 size-4 shrink-0" />
              <span class="flex flex-col">
                <span>New content only</span>
                <span class="text-xs text-base-content/70">
                  This page and its files, with nobody's membership read.
                </span>
              </span>
            </button>
            <button
              type="submit"
              id="resync-page"
              formaction={@resync_path}
              class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
            >
              <.icon name="hero-arrow-path-rounded-square" class="mt-0.5 size-4 shrink-0" />
              <span class="flex flex-col">
                <span>Force full page re-sync</span>
                <span class="text-xs text-base-content/70">
                  Fetches again even where Confluence says nothing changed.
                </span>
              </span>
            </button>
          </.more_menu>
        </div>
      </form>
      {render_slot(@actions)}
    </div>
    """
  end

  @doc """
  The administrator's refresh of a whole space.

  Offered where the space itself is: its landing page, its overview, and the
  home page that is a space's front door. Freshness is the question those
  screens answer, so the press that repairs it belongs there rather than one
  screen away in the admin area. A reader is never offered it, and the
  controller refuses it as well.
  """
  attr :space, :map, required: true
  attr :admin?, :boolean, default: false

  def space_sync(assigns) do
    ~H"""
    <form
      :if={@admin?}
      id="sync-space-form"
      action={URLs.space_sync_path(@space.key)}
      method="post"
      class="inline-flex"
    >
      <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
      <div class="join">
        <button
          type="submit"
          class="btn btn-outline btn-xs join-item gap-1"
          title="Administrators only: read this space's pages, attachments and permissions from Confluence again, copying what changed"
        >
          <.icon name="hero-arrow-path" class="size-3.5" /> Sync space
        </button>
        <.more_menu
          id="sync-space-more"
          label="More ways to read this space"
          note="Each entry says what it reads."
          caret_class="btn btn-outline btn-xs join-item"
        >
          <button
            type="submit"
            id="sync-space-content"
            formaction={URLs.space_sync_path(@space.key) <> "?identities=skip"}
            class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
          >
            <.icon name="hero-document-arrow-down" class="mt-0.5 size-4 shrink-0" />
            <span class="flex flex-col">
              <span>New content only</span>
              <span class="text-xs text-base-content/70">
                The space's pages and files, with nobody's membership read.
              </span>
            </span>
          </button>
          <button
            type="submit"
            id="resync-space-form"
            formaction={URLs.space_resync_path(@space.key)}
            class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
          >
            <.icon name="hero-arrow-path-rounded-square" class="mt-0.5 size-4 shrink-0" />
            <span class="flex flex-col">
              <span>Force full space re-sync</span>
              <span class="text-xs text-base-content/70">
                Every page of the space again, changed or not.
              </span>
            </span>
          </button>
        </.more_menu>
      </div>
    </form>
    """
  end

  attr :status, :string, default: "current"
  attr :type, :string, default: "page"
  attr :subtype, :string, default: nil

  def badges(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-1.5">
      <span
        :if={@subtype == "live"}
        id="page-live-doc"
        class="badge badge-secondary badge-sm gap-1"
        title="Confluence calls this a live doc: it is edited continuously, so this copy is a snapshot"
      >
        <.icon name="hero-bolt" class="size-3" /> Live doc
      </span>
      <span :if={@type == "blogpost"} class="badge badge-info badge-sm gap-1">
        <.icon name="hero-newspaper" class="size-3" /> Blog post
      </span>
      <span :if={@status == "archived"} class="badge badge-neutral badge-sm gap-1">
        <.icon name="hero-archive-box" class="size-3" /> Archived
      </span>
      <span :if={@status == "draft"} class="badge badge-warning badge-sm gap-1">
        <.icon name="hero-pencil-square" class="size-3" /> Draft
      </span>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :icon, :string, default: "hero-information-circle"
  attr :class, :any, default: nil
  attr :id, :string, default: nil

  slot :inner_block, required: true

  def rail_section(assigns) do
    ~H"""
    <section
      id={@id}
      class={["rounded-xl border border-base-300/70 bg-base-100/60 p-4", @class]}
    >
      <h2 class="mb-2 flex items-center gap-1.5 text-[11px] font-semibold uppercase tracking-wider text-base-content/70">
        <.icon name={@icon} class="size-3.5" /> {@title}
      </h2>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :page, :map, required: true
  attr :attachments, :list, required: true

  def attachment_list(assigns) do
    ~H"""
    <div :if={@attachments == []} class="text-xs text-base-content/70">No attachments.</div>
    <ul :if={@attachments != []} class="space-y-2">
      <li :for={attachment <- @attachments} class="group flex items-center gap-2">
        <span class="grid size-7 shrink-0 place-items-center rounded-md bg-base-200 text-base-content/70">
          <.icon name={icon_for(attachment.media_type)} class="size-3.5" />
        </span>
        <a
          href={
            URLs.attachment_path(
              @page.space.key,
              @page.confluence_id,
              attachment.confluence_id,
              attachment.filename
            )
          }
          class="min-w-0 flex-1 truncate text-xs font-medium text-primary hover:underline"
          download={attachment.filename}
          title={attachment.filename}
        >
          {attachment.filename}
        </a>
        <span class="shrink-0 text-[10px] tabular-nums text-base-content/70">
          {ConfluencePhxMirror.Mirror.Attachment.human_size(attachment.byte_size)}
        </span>
      </li>
    </ul>
    """
  end

  # The icon a file's media type earns, first match winning: a picture, a
  # document, a table, an archive, and the plain clip for everything else.
  @attachment_icons [
    {"image/", "hero-photo"},
    {"pdf", "hero-document"},
    {"csv", "hero-table-cells"},
    {"zip", "hero-archive-box"}
  ]

  defp icon_for(media_type) do
    type = media_type || ""

    Enum.find_value(@attachment_icons, "hero-paper-clip", fn {mark, icon} ->
      String.contains?(type, mark) && icon
    end)
  end

  @doc """
  Previous/next links for a server-rendered list.

  These screens are plain controller responses, so paging is a pair of links the
  browser follows; the LiveView catalogs page with events instead.
  """
  attr :path, :string, required: true, doc: "the list's own path, without ?offset"
  attr :offset, :integer, required: true
  attr :count, :integer, required: true, doc: "rows in this window"
  attr :per_page, :integer, required: true
  attr :more?, :boolean, required: true

  def page_nav(assigns) do
    ~H"""
    <div
      :if={@more? or @offset > 0}
      class="mt-8 flex flex-wrap items-center justify-center gap-2 border-t border-base-300/60 pt-4"
    >
      <.link
        :if={@offset > 0}
        href={offset_path(@path, max(@offset - @per_page, 0))}
        class="btn btn-sm btn-ghost gap-2"
      >
        <.icon name="hero-arrow-left" class="size-4" /> Previous
      </.link>
      <p class="text-xs text-base-content/70">
        Showing {@offset + 1}–{@offset + @count}{if @more?, do: " · more results"}
      </p>
      <.link
        :if={@more?}
        href={offset_path(@path, @offset + @per_page)}
        class="btn btn-sm btn-ghost gap-2"
      >
        Next page <.icon name="hero-arrow-right" class="size-4" />
      </.link>
    </div>
    """
  end

  defp offset_path(path, 0), do: path
  defp offset_path(path, offset), do: path <> "?offset=#{offset}"

  attr :pages, :list, required: true
  attr :empty, :string, default: "Nothing here yet."

  attr :space_key, :string,
    default: nil,
    doc: """
    The space the rows come from, when the caller knows it. A space's own
    screens read their lists without preloading each row's space, and this is
    what they link with instead.
    """

  def page_list(assigns) do
    ~H"""
    <p :if={@pages == []} class="text-xs text-base-content/70">{@empty}</p>
    <ul :if={@pages != []} class="space-y-2">
      <li :for={page <- @pages}>
        <.link
          href={URLs.page_path(@space_key || row_space_key(page), page.confluence_id, page.slug)}
          class="group flex items-start gap-2"
        >
          <.icon
            name={if page.type == "blogpost", do: "hero-newspaper", else: "hero-document-text"}
            class="mt-0.5 size-3.5 shrink-0 text-base-content/70"
          />
          <span class="min-w-0">
            <span class="block truncate text-xs font-medium group-hover:text-primary">{page.title}</span>
            <span class="block text-[10px] text-base-content/70">
              {@space_key || row_space_key(page)} · {Time.ago(page.external_updated_at)}
            </span>
          </span>
        </.link>
      </li>
    </ul>
    """
  end

  # A cross-space list (`Catalog.pages_with_label/3`) reads the key of each row's
  # own space beside the fields the row draws; a space's own screens pass one key
  # for the whole list, and a page that arrived as a row carries its preloaded
  # space instead.
  defp row_space_key(%{space_key: key}) when is_binary(key), do: key
  defp row_space_key(%{space: %{key: key}}), do: key

  @doc """
  A mirrored page's own HTML.

  The body was sanitised by `ConfluencePhxMirror.Sync.Renderer` before it was
  stored — active content is already gone — so it is rendered as HTML rather
  than read as text.
  """
  attr :html, :string, required: true

  # Sanitised at ingest; see the doc above.
  # sobelow_skip ["XSS.Raw"]
  def confluence_body(assigns) do
    ~H"""
    {Phoenix.HTML.raw(@html)}
    """
  end

  attr :page, :map, required: true
  attr :comments, :list, required: true

  attr :identities?, :boolean,
    required: true,
    doc: "whether this reader may be shown who commented"

  # Comment bodies go through Sync.Renderer, which strips scripts and event
  # handlers before they are stored, exactly like page bodies.
  # sobelow_skip ["XSS.Raw"]
  def comment_thread(assigns) do
    roots = Enum.filter(assigns.comments, &is_nil(&1.parent_id))
    replies = Enum.group_by(Enum.reject(assigns.comments, &is_nil(&1.parent_id)), & &1.parent_id)

    # A reader who may not be shown names is shown none here either: the
    # initials bubble is the name, spelled shorter.
    assigns =
      assign(assigns,
        roots: roots,
        replies: replies,
        authors?: assigns.identities?
      )

    ~H"""
    <section id="comments" class="mt-8 border-t border-base-300/70 pt-4">
      <h2 class="mb-4 flex items-center gap-2 text-sm font-semibold">
        <.icon name="hero-chat-bubble-left-right" class="size-4 text-base-content/70" /> Comments
        <span class="badge badge-ghost badge-sm">{length(@comments)}</span>
      </h2>
      <p :if={@comments == []} class="text-sm text-base-content/70">
        No comments on the original page.
      </p>
      <div class="space-y-5">
        <article :for={comment <- @roots} class="flex gap-3">
          <span
            :if={@authors?}
            class="mt-0.5 grid size-8 shrink-0 place-items-center rounded-full bg-base-200 text-xs font-semibold text-base-content/70"
          >
            {initials(comment.author_name)}
          </span>
          <div class="min-w-0 flex-1">
            <div class="flex flex-wrap items-baseline gap-2">
              <span :if={@authors?} class="text-sm font-medium">
                {comment.author_name || "Anonymous"}
              </span>
              <.local_time
                at={comment.external_created_at}
                class="text-[11px] text-base-content/70"
              >
                {Time.ago(comment.external_created_at)}
              </.local_time>
            </div>
            <div class="confluence-content mt-1 text-sm">
              {Phoenix.HTML.raw(comment.body_export || "")}
            </div>
            <div
              :for={reply <- Map.get(@replies, comment.id, [])}
              class="mt-3 flex gap-3 border-l-2 border-base-300/70 pl-3"
            >
              <span
                :if={@authors?}
                class="mt-0.5 grid size-6 shrink-0 place-items-center rounded-full bg-base-200 text-[10px] font-semibold text-base-content/70"
              >
                {initials(reply.author_name)}
              </span>
              <div class="min-w-0 flex-1">
                <div class="flex flex-wrap items-baseline gap-2">
                  <span :if={@authors?} class="text-xs font-medium">{reply.author_name}</span>
                  <.local_time
                    at={reply.external_created_at}
                    class="text-[10px] text-base-content/70"
                  >
                    {Time.ago(reply.external_created_at)}
                  </.local_time>
                </div>
                <div class="confluence-content mt-1 text-sm">
                  {Phoenix.HTML.raw(reply.body_export || "")}
                </div>
              </div>
            </div>
          </div>
        </article>
      </div>
    </section>
    """
  end

  @doc "Two letters for the avatar bubble of an author."
  def initials(nil), do: "?"

  def initials(name) do
    name
    |> String.split(~r/[\s@._-]+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join(&String.first/1)
    |> String.upcase()
    |> case do
      "" -> "?"
      value -> value
    end
  end

  attr :id, :string, default: nil
  attr :icon, :string, default: "hero-magnifying-glass"
  attr :title, :string, required: true
  attr :body, :string, default: nil

  slot :inner_block

  def empty_state(assigns) do
    ~H"""
    <div
      id={@id}
      class="rounded-xl border border-dashed border-base-300 bg-base-200/30 px-6 py-12 text-center"
    >
      <div class="mx-auto grid size-11 place-items-center rounded-full bg-base-200 text-base-content/70">
        <.icon name={@icon} class="size-5" />
      </div>
      <h2 class="mt-3 text-sm font-semibold">{@title}</h2>
      <p :if={@body} class="mx-auto mt-1 max-w-md text-xs text-base-content/70">{@body}</p>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :result, :map, required: true
  attr :terms, :list, default: []

  attr :identities?, :boolean,
    required: true,
    doc: "whether this reader may be shown who commented"

  def search_hit(assigns) do
    ~H"""
    <article
      data-hit
      class="group relative rounded-xl border border-base-300/70 bg-base-100 p-4 transition hover:border-primary/40 hover:shadow-sm"
    >
      <div class="min-w-0">
        <.link
          href={URLs.page_path(@result.space.key, @result.page.confluence_id, @result.page.slug)}
          data-hit-link
          class="block min-w-0 text-base font-semibold text-base-content after:absolute after:inset-0 after:content-[''] group-hover:text-primary"
        >
          <span class="block truncate">{highlight(@result.page.title, @terms)}</span>
        </.link>
        <div class="mt-0.5 flex flex-wrap items-center gap-2 text-[11px] text-base-content/70">
          <span class="badge badge-ghost badge-xs">{@result.space.key}</span>
          <span>{@result.page.space.name}</span>
          <span aria-hidden="true">·</span>
          <span>Updated {Time.ago(@result.page.external_updated_at)}</span>
        </div>
      </div>
      <p
        :if={@result.comment}
        data-comment-hit
        class="mt-1 flex flex-wrap items-center gap-1.5 text-[11px] text-base-content/70"
      >
        <.icon name="hero-chat-bubble-left-right" class="size-3" />
        <span>Comment by {Publishing.byline(@result.comment.author_name, @identities?) || "Anonymous"}</span>
        <span aria-hidden="true">·</span>
        <span>{Time.ago(@result.comment.external_created_at)}</span>
      </p>
      <p class="mt-2 line-clamp-2 text-xs leading-relaxed text-base-content/70">
        {highlight(@result.snippet, @terms)}
      </p>
      <div class="relative z-10 mt-2"><.label_chips labels={@result.page.labels} /></div>
    </article>
    """
  end

  @doc """
  Escapes text and wraps query terms in `<mark>`.

  Terms only ever come from the query parser (letters/digits/underscore), and
  the text is escaped before highlighting, so this cannot inject markup.
  """
  def highlight(nil, _terms), do: ""

  # The text is escaped before any markup is added; only our own <mark> tags
  # are ever raw here, and search terms are escaped into them by the caller.
  # sobelow_skip ["XSS.Raw"]
  def highlight(text, terms) do
    escaped = text |> to_string() |> Plug.HTML.html_escape() |> IO.iodata_to_binary()

    pattern =
      terms
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(String.length(&1) < 2))
      |> Enum.map_join("|", &Regex.escape/1)

    if pattern == "" do
      Phoenix.HTML.raw(escaped)
    else
      ~r/(#{pattern})/iu
      |> Regex.replace(escaped, fn match ->
        ~s(<mark class="rounded bg-warning/30 px-0.5 text-base-content">#{match}</mark>)
      end)
      |> Phoenix.HTML.raw()
    end
  end

  attr :space, :map, required: true
  attr :active, :atom, required: true, doc: ":overview, :pages, :blog or :attachments"

  @doc "Confluence-style tabs shown on every space view."
  def space_tabs(assigns) do
    key = assigns.space.key

    assigns =
      assign(assigns,
        tabs: [
          {:overview, "Overview", URLs.space_overview_path(key), :page},
          {:pages, "Pages", URLs.space_pages_path(key), :live},
          {:blog, "Blog", URLs.space_blog_path(key), :live},
          {:attachments, "Attachments", URLs.space_attachments_path(key), :live}
        ]
      )

    ~H"""
    <nav class="-mb-px flex gap-1 overflow-x-auto" aria-label="Space sections">
      <.space_tab
        :for={{id, label, path, kind} <- @tabs}
        label={label}
        path={path}
        kind={kind}
        active={id == @active}
      />
    </nav>
    """
  end

  attr :label, :string, required: true
  attr :path, :string, required: true
  attr :kind, :atom, required: true, values: [:live, :page]
  attr :active, :boolean, required: true

  # The overview is a controller render, the other three are LiveViews: asking
  # LiveView to navigate to a page that is not one logs a failed navigate and
  # reloads the window anyway.
  defp space_tab(%{kind: :live} = assigns) do
    ~H"""
    <.link navigate={@path} aria-current={@active && "page"} class={tab_class(@active)}>
      {@label}
    </.link>
    """
  end

  defp space_tab(assigns) do
    ~H"""
    <.link href={@path} aria-current={@active && "page"} class={tab_class(@active)}>
      {@label}
    </.link>
    """
  end

  defp tab_class(active) do
    [
      "flex min-h-11 items-center border-b-2 px-3 text-sm transition sm:min-h-10",
      if(active,
        do: "border-primary font-semibold text-primary",
        else:
          "border-transparent text-base-content/70 hover:border-base-300 hover:text-base-content"
      )
    ]
  end

  attr :space, :map, required: true
  attr :count, :integer, default: 0
  attr :blog_posts, :integer, default: nil
  attr :updated_at, :any, default: nil

  def space_card(assigns) do
    ~H"""
    <.link
      href={~p"/spaces/#{@space.key}"}
      class="group flex min-h-14 items-center gap-3 px-4 py-3 transition hover:bg-base-200/40 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary/50 focus-visible:ring-inset"
    >
      <%= if @space.icon_blob_key do %>
        <img
          src={~p"/spaces/#{@space.key}/icon"}
          alt=""
          width="36"
          height="36"
          loading="lazy"
          class="size-9 shrink-0 rounded-md object-cover"
        />
      <% else %>
        <%!-- No icon mirrored: the key is the space's own picture. --%>
        <span class="flex h-9 w-16 shrink-0 items-center justify-center rounded-md bg-base-200 px-1 text-[11px] font-semibold uppercase tracking-wide text-base-content/70">
          <span class="truncate">{@space.key}</span>
        </span>
      <% end %>
      <span class="min-w-0 flex-1">
        <span class="block truncate text-sm font-semibold group-hover:text-primary">
          {@space.name}
        </span>
        <span class="mt-0.5 block truncate text-xs text-base-content/70">
          {@space.description || "No description."}
        </span>
        <span :if={@space.labels != []} class="mt-1 flex flex-wrap gap-1">
          <span :for={label <- @space.labels} class="badge badge-ghost badge-xs">{label}</span>
        </span>
      </span>
      <span class="hidden shrink-0 text-right text-[11px] tabular-nums text-base-content/70 sm:block">
        {space_meta(@count, @blog_posts, @updated_at)}
      </span>
      <span class="shrink-0 text-[11px] tabular-nums text-base-content/70 sm:hidden">
        {@count}
      </span>
      <.icon name="hero-chevron-right" class="size-4 shrink-0 opacity-40" />
    </.link>
    """
  end

  # What a space row says about itself, in one line: how much is in it, and when
  # it last moved.
  defp space_meta(count, blog_posts, updated_at) do
    [
      plural(count, "page", "pages"),
      blog_posts not in [nil, 0] && plural(blog_posts, "blog post", "blog posts"),
      updated_at && "updated " <> Time.ago(updated_at)
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" · ")
  end

  defp plural(1, one, _many), do: "1 " <> one
  defp plural(count, _one, many), do: "#{count} " <> many

  attr :label, :string, required: true
  attr :value, :any, default: nil, doc: "plain text; reach for the slot when it needs markup"
  slot :inner_block

  def kv(assigns) do
    ~H"""
    <div class="flex items-baseline justify-between gap-3 border-b border-base-300/50 py-1.5 last:border-0">
      <dt class="text-[11px] uppercase tracking-wide text-base-content/70">{@label}</dt>
      <dd class="min-w-0 truncate text-right text-xs font-medium">
        {if @inner_block == [], do: @value, else: render_slot(@inner_block)}
      </dd>
    </div>
    """
  end
end
