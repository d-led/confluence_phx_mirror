defmodule ConfluencePhxMirror.Catalog do
  @moduledoc """
  The browsable catalogs: the space directory, the people and label indexes, and
  a space's pages, blog posts and attachments.

  Every catalog answers the same question — "which entries match what the reader
  typed?" — so they all return the same shape:

      %{items: [...], more?: boolean}

  `more?` says another page of matches exists, which is all a "load more" button
  needs and cheaper than counting thousands of rows.

  Matching is free-form: `tokens/1` splits the filter text into words and an
  entry must contain *every* one of them, so `eng arch` finds the engineering
  space's architecture pages without anyone learning a query syntax. Filtering
  and paging happen in the same SQL statement, so a catalog sends one page of
  rows to a reader whether the mirror holds ten spaces or ten thousand.
  """

  import Ecto.Query
  import ConfluencePhxMirror.Query, only: [like_ci: 2]

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Authorization
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.{Attachment, Counters, GroupMember, Label, Page, Space}
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync.SpaceScope

  @default_limit 50
  @max_limit 200

  # A filter box is not a query language: ten words already narrow a catalog to
  # nothing, and the cap keeps a pathological paste from becoming thousands of
  # `where` clauses.
  @max_tokens 10

  @type page :: %{items: list(), more?: boolean()}

  # ---------------------------------------------------------------------------
  # What the reader typed
  # ---------------------------------------------------------------------------

  @doc """
  Splits filter text into the tokens every match has to contain.

  Whitespace separates tokens and case does not matter, so `Arch  ENG eng` asks
  the same question as `eng arch`. A blank filter asks for everything.
  """
  @spec tokens(term()) :: [String.t()]
  def tokens(text) when is_binary(text) do
    text
    |> String.split(~r/\s+/u, trim: true)
    |> Enum.map(&String.downcase/1)
    |> Enum.uniq()
    |> Enum.take(@max_tokens)
  end

  def tokens(_blank), do: []

  # The `LIKE` pattern for one token: the token, anywhere in the value. `%`, `_`
  # and `\` are escaped, so a reader looking for `100%` searches for a literal
  # percent sign instead of matching everything.
  defp contains(token) when is_binary(token) do
    "%" <> String.replace(token, ["\\", "%", "_"], &("\\" <> &1)) <> "%"
  end

  # ---------------------------------------------------------------------------
  # Catalogs
  # ---------------------------------------------------------------------------

  @doc """
  A page of the space directory: every space the reader may see, with the
  counts and the latest change its card shows.
  """
  @spec spaces(Scope.t(), keyword()) :: page()
  def spaces(%Scope{} = scope, opts \\ []) do
    from(s in Space, as: :space)
    |> SpaceScope.in_scope()
    |> Authorization.restrict_spaces(scope)
    |> matching(opts[:q], &space_contains/2)
    |> order_by([s], asc: s.name)
    |> page(opts)
    |> with_content_counts()
  end

  defp space_contains(query, pattern) do
    where(
      query,
      [s],
      like_ci(s.name, ^pattern) or like_ci(s.key, ^pattern) or like_ci(s.description, ^pattern)
    )
  end

  # What a card shows, counted for the spaces on the page rather than for the
  # mirror. A group-by over every page answers the same numbers — it is how this
  # read before — and it prices the whole catalogue to draw twenty-one cards:
  # 48–68 ms warm on the 130 000-page mirror, and it grows with the site. Asking
  # per listed space grows with the page instead (~5 ms), because it is an index
  # scan per space (`pages_live_by_space_index`).
  #
  # A space with nothing live in it is a card with zeros, not a missing card, so
  # the counts are joined onto the spaces rather than the other way round.
  defp with_content_counts(%{items: []} = page), do: page

  defp with_content_counts(%{items: spaces} = page) do
    ids = Enum.map(spaces, & &1.id)

    counts =
      from(p in Page,
        where: p.space_id in ^ids and is_nil(p.deleted_at),
        group_by: p.space_id,
        select: %{
          space_id: p.space_id,
          pages: filter(count(p.id), p.type == "page"),
          blog_posts: filter(count(p.id), p.type == "blogpost"),
          updated_at: max(p.external_updated_at)
        }
      )
      |> Repo.all()
      |> Map.new(&{&1.space_id, &1})

    items =
      Enum.map(spaces, fn space ->
        count = Map.get(counts, space.id, empty_count())

        %{
          space: space,
          pages: count.pages,
          blog_posts: count.blog_posts,
          updated_at: count.updated_at
        }
      end)

    %{page | items: items}
  end

  defp empty_count, do: %{pages: 0, blog_posts: 0, updated_at: nil}

  @doc """
  A page of the people directory: the authors of mirrored content, with how much
  readable content each of them wrote.
  """
  @spec people(Scope.t(), keyword()) :: page()
  def people(%Scope{} = scope, opts \\ []) do
    scope
    |> identities()
    |> matching(opts[:q], &identity_contains/2)
    |> order_by([i], asc_nulls_last: i.name)
    |> page(opts)
    |> with_groups()
  end

  # Two things name a person, and a directory that reads only one of them is a
  # directory of authors, not of people. Content names its author; a group names
  # its members, and that is the only list of identities Confluence Cloud still
  # answers — it is where somebody who never wrote anything appears at all.
  #
  # The byline half stays inside the reader's permissions, so its page count is
  # the reader's count. A group is not content: naming a colleague who belongs
  # to a mirrored group is what Confluence's own people directory does.
  defp identities(%Scope{} = scope) do
    union = union_all(bylines(scope), ^group_members())

    from(i in subquery(union),
      group_by: [i.account_id],
      select: %{
        account_id: i.account_id,
        name: max(i.name),
        pages: max(i.pages),
        updated_at: max(i.updated_at)
      }
    )
    |> subquery()
  end

  defp bylines(%Scope{} = scope) do
    from(p in Page,
      as: :page,
      where: is_nil(p.deleted_at) and not is_nil(p.author_name),
      group_by: [fragment("coalesce(?, ?)", p.author_account_id, p.author_name)],
      select: %{
        account_id: fragment("coalesce(?, ?)", p.author_account_id, p.author_name),
        name: max(p.author_name),
        pages: count(p.id),
        updated_at: max(p.external_updated_at)
      }
    )
    |> Authorization.restrict_pages(scope)
  end

  defp group_members do
    from(m in GroupMember,
      where: not is_nil(m.account_id),
      group_by: [m.account_id],
      select: %{
        account_id: m.account_id,
        name: max(coalesce(m.display_name, m.account_id)),
        pages: type(^0, :integer),
        updated_at: type(^nil, :utc_datetime)
      }
    )
  end

  # The group list is read once for the page of rows, not once per row.
  defp with_groups(%{items: items} = page) do
    groups = Mirror.groups_by_subject(Enum.map(items, & &1.account_id))

    %{page | items: Enum.map(items, &Map.put(&1, :groups, Map.get(groups, &1.account_id, [])))}
  end

  defp identity_contains(query, pattern) do
    where(query, [i], like_ci(i.name, ^pattern) or like_ci(i.account_id, ^pattern))
  end

  @doc """
  A page of the label index: every label carried by a page the reader may open,
  and how many such pages carry it.

  The count is the reader's count. A label that only appears on a restricted
  page does not appear here at all, and one that appears on both counts only
  the half the reader can open — the index would otherwise answer questions
  about content the reader never gets to see.
  """
  @spec labels(Scope.t(), keyword()) :: page()
  def labels(%Scope{} = scope, opts \\ []) do
    scope
    |> counted_label_query()
    |> matching(opts[:q], &label_contains/2)
    |> order_by([l], asc: l.name)
    |> page(opts)
  end

  @doc """
  Labels with the number of readable pages that carry each one.

  Options:

    * `:order` — `:name` (alphabetical, the default) or `:popular` (most pages
      first, ties broken by name)
    * `:limit` — how many labels to answer with; `nil` (the default) means all
      of them

  Both are applied in the query: a screen that shows a dozen labels asks the
  database for a dozen, it does not pull the label table into memory to slice
  it. Counting a label means counting the pages that carry it — a pass over
  `page_labels` joined to `pages`, which at thirty thousand pages is ninety
  milliseconds and grows with the site. When every reader sees the same pages
  (no restrictions, or an administrator) the answer is a fact about the
  content, so it is computed once per version (see `Mirror.Counters`); a mirror
  that restricts content asks the question per reader instead.
  """
  @spec label_counts(Scope.t(), keyword()) :: [%{name: String.t(), pages: non_neg_integer()}]
  def label_counts(%Scope{} = scope, opts \\ []) do
    order = Keyword.get(opts, :order, :name)
    limit = Keyword.get(opts, :limit)

    if Authorization.uniform_readership?(scope) do
      Counters.fetch({:label_counts, order, limit}, fn ->
        scope |> counted_labels(order, limit) |> Repo.all()
      end)
    else
      scope |> counted_labels(order, limit) |> Repo.all()
    end
  end

  defp counted_labels(scope, order, limit) do
    scope
    |> counted_label_query()
    |> subquery()
    |> order_counted(order)
    |> limit_counted(limit)
    |> select([c], %{name: c.name, pages: c.pages})
  end

  defp order_counted(counted, :name), do: order_by(counted, [c], asc: c.name)
  defp order_counted(counted, :popular), do: order_by(counted, [c], desc: c.pages, asc: c.name)

  defp limit_counted(counted, nil), do: counted
  defp limit_counted(counted, limit) when is_integer(limit), do: limit(counted, ^limit)

  defp label_count_query(scope) do
    from(l in Label,
      join: p in assoc(l, :pages),
      as: :page,
      where: is_nil(p.deleted_at),
      group_by: l.id
    )
    |> Authorization.restrict_pages(scope)
  end

  defp counted_label_query(scope) do
    scope
    |> label_count_query()
    |> select([l], %{id: l.id, name: l.name, pages: count(as(:page).id)})
  end

  defp label_contains(query, pattern) do
    where(query, [l], like_ci(l.name, ^pattern))
  end

  @doc """
  A page of every page the reader may open, newest first.

  The ordering, the authorization and the window are all part of the query: a
  mirror with thirty thousand pages answers this with a dozen rows, not with
  the whole table filtered in memory.
  """
  @spec recent(Scope.t(), keyword()) :: page()
  def recent(%Scope{} = scope, opts \\ []) do
    scope
    |> readable_pages_query(opts)
    |> order_by([p], desc: p.external_updated_at)
    |> preload(:space)
    |> page(opts)
  end

  @doc """
  A page of the newest changes, as the rows a change card draws.

  The home page and `/recent` list the last pages that moved, and a row draws a
  title, the space it lives in, a kind, an author, an age and — on `/recent` —
  the opening of the page's own words. A whole page row is every column a page
  has, `body_storage` and `body_export` included: 37 kB of row data for the home
  page's nine and 59 kB for the recent page's twenty-six on the 130 000-page
  mirror, where the fields a card draws are 1.3 kB and 4.8 kB. The excerpt is
  cut in the database, as the blog card's is.

  `recent/2` stays the whole rows: the API and the MCP tool answer with a page
  and hand it to code that expects one.
  """
  @spec recent_cards(Scope.t(), keyword()) :: page()
  def recent_cards(%Scope{} = scope, opts \\ []) do
    scope
    |> readable_pages_query(opts)
    |> order_by([p], desc: p.external_updated_at)
    |> cards()
    # A change says whether it created the page or edited it, which Confluence
    # spells as "still at its first version".
    |> select_merge([p], %{version_number: p.version_number})
    |> page(opts)
  end

  @doc "How many pages the reader may open. Options: `:space_id`."
  @spec count_pages(Scope.t(), keyword()) :: non_neg_integer()
  def count_pages(%Scope{} = scope, opts \\ []) do
    scope
    |> readable_pages_query(opts)
    |> select([p], count(p.id))
    |> Repo.one()
  end

  @doc """
  A page of the readable pages carrying one label, newest first.
  """
  @spec pages_with_label(Scope.t(), String.t(), keyword()) :: page()
  def pages_with_label(%Scope{} = scope, name, opts \\ []) when is_binary(name) do
    name = Label.normalise(name)

    scope
    |> readable_pages_query(opts)
    |> join(:inner, [p], l in assoc(p, :label_records), as: :label)
    |> where([label: l], l.name == ^name)
    |> order_by([p], desc: p.external_updated_at)
    |> cards()
    |> page(opts)
  end

  @doc """
  A page of the readable pages one Confluence account wrote, newest first.
  """
  @spec pages_by_author(Scope.t(), String.t(), keyword()) :: page()
  def pages_by_author(%Scope{} = scope, account_id, opts \\ []) when is_binary(account_id) do
    scope
    |> readable_pages_query(opts)
    |> where(
      [p],
      p.author_account_id == ^account_id or
        (is_nil(p.author_account_id) and p.author_name == ^account_id)
    )
    |> order_by([p], desc: p.external_updated_at)
    |> cards()
    |> page(opts)
  end

  defp readable_pages_query(scope, opts) do
    from(p in Page, as: :page, where: is_nil(p.deleted_at))
    |> where_space(opts[:space_id])
    |> Authorization.restrict_pages(scope)
  end

  defp where_space(query, nil), do: query
  defp where_space(query, space_id), do: where(query, [p], p.space_id == ^space_id)

  @doc """
  A page of one space's content.

  Options: `:type` (`"page"`, `"blogpost"` or `nil` for both) and `:sort`
  (`:title`, the default, or `:recent`).
  """
  @spec contents(Space.t(), keyword()) :: page()
  def contents(%Space{id: space_id}, opts \\ []) do
    from(p in Page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at)
    )
    |> where_type(opts[:type])
    |> matching(opts[:q], &content_contains/2)
    |> order_by([p], ^order_contents(opts[:sort]))
    |> cards()
    |> page(opts)
  end

  defp content_contains(query, pattern) do
    where(query, [p], like_ci(p.title, ^pattern) or like_ci(p.author_name, ^pattern))
  end

  defp where_type(query, nil), do: query
  defp where_type(query, type) when is_binary(type), do: where(query, [p], p.type == ^type)

  defp order_contents(:recent), do: [desc: :external_updated_at]
  defp order_contents(_title), do: [asc: :title]

  @doc """
  A page of one space's attachments, found by file name, media type or by the
  title of the page they hang off.
  """
  @spec attachments(Space.t(), keyword()) :: page()
  def attachments(%Space{id: space_id}, opts \\ []) do
    from(a in Attachment,
      join: p in assoc(a, :page),
      where: p.space_id == ^space_id and is_nil(p.deleted_at),
      # The page a file hangs off is drawn, not read: its title and the three
      # fields its link needs, rather than the row (and the two bodies) it is
      # stored as. `page_id`, `page.id` and `page.space_id` stay for the
      # readability filter the caller applies to the window.
      select: %{
        id: a.id,
        page_id: a.page_id,
        confluence_id: a.confluence_id,
        filename: a.filename,
        media_type: a.media_type,
        byte_size: a.byte_size,
        version_number: a.version_number,
        external_updated_at: a.external_updated_at,
        page: %{
          id: p.id,
          space_id: p.space_id,
          confluence_id: p.confluence_id,
          type: p.type,
          slug: p.slug,
          title: p.title
        }
      }
    )
    |> matching(opts[:q], &attachment_contains/2)
    |> order_by([a], asc: a.filename)
    |> page(opts)
  end

  defp attachment_contains(query, pattern) do
    where(
      query,
      [a, p],
      like_ci(a.filename, ^pattern) or like_ci(a.media_type, ^pattern) or
        like_ci(p.title, ^pattern)
    )
  end

  # ---------------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------------

  # Applies one `where` per token, so an entry has to match all of them.
  defp matching(query, blank, _clause) when blank in [nil, ""], do: query

  defp matching(query, q, clause) do
    Enum.reduce(tokens(q), query, fn token, query -> clause.(query, contains(token)) end)
  end

  # What a catalog card draws, and nothing else.
  #
  # A page row carries two body columns — `body_storage` and `body_text` — that
  # no list draws, and a page of 51 rows moved 30 kB of rows to answer 7 kB of
  # fields on the 173 MB mirror. The blog card's excerpt is the one body a list
  # shows, so it is cut in the database: 280 characters of it, not a whole body
  # sliced in Elixir.
  #
  # `space_key` rides along because a cross-space list (a label, an author) links
  # each row to its own space; a space's own catalog ignores it and links with the
  # space the route named. `id` and `space_id` stay because the caller filters the
  # window by the reader's permissions (`Authorization.readable_pages/2`). The
  # space is joined by name, because the query it is added to may already carry
  # joins of its own.
  defp cards(query) do
    query
    |> join(:inner, [p], s in Space, as: :card_space, on: s.id == p.space_id)
    |> select([p, card_space: s], %{
      id: p.id,
      space_id: p.space_id,
      space_key: s.key,
      space_name: s.name,
      confluence_id: p.confluence_id,
      type: p.type,
      status: p.status,
      title: p.title,
      slug: p.slug,
      author_name: p.author_name,
      external_updated_at: p.external_updated_at,
      labels: p.labels,
      excerpt: fragment("substr(coalesce(?, ''), 1, 280)", p.body_text)
    })
  end

  # Fetches one row more than asked for: the extra row is how `more?` knows
  # another page exists without a second counting query.
  defp page(query, opts) do
    per_page = per_page(opts[:limit])
    offset = max(opts[:offset] || 0, 0)

    rows =
      query
      |> limit(^(per_page + 1))
      |> offset(^offset)
      |> Repo.all()

    {items, rest} = Enum.split(rows, per_page)
    %{items: items, more?: rest != []}
  end

  defp per_page(nil), do: @default_limit
  defp per_page(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)
  defp per_page(_invalid), do: @default_limit
end
