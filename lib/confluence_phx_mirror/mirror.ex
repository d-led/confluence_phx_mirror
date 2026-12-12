defmodule ConfluencePhxMirror.Mirror do
  @moduledoc """
  Read/write access to mirrored Confluence content.

  Reads serve the web UI and the API; writes are used only by the sync
  pipeline. Queries always ignore pages that were deleted in Confluence, and
  preload the space where the caller has none — a page URL depends on it, so a
  list that crosses spaces carries its space, and a screen that already holds
  the space does not ask again.

  Totals that need a scan of the content (see `Mirror.Counters`) are computed
  once per content version, not once per request.
  """

  import Ecto.Query
  import ConfluencePhxMirror.Query, only: [like_ci: 2, paged: 3]

  alias ConfluencePhxMirror.Mirror.{
    Attachment,
    Comment,
    Counters,
    GroupMember,
    Label,
    Link,
    Page,
    PageProperty,
    Person,
    Space
  }

  alias ConfluencePhxMirror.Accounts.User
  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Mirror.{PageRestriction, Search, SpacePermission}
  alias ConfluencePhxMirror.Publishing
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync.SpaceScope

  # ---------------------------------------------------------------------------
  # Spaces
  # ---------------------------------------------------------------------------

  @doc """
  Mirrored spaces by name.

  Options: `:limit` — the search screen's space menus take a window and leave
  the directory to `/spaces`; `:offset` — which page of them to start at;
  `:query` — a case-insensitive match on the name or the key, run here rather
  than in a browser, so a site with hundreds of spaces sends forty rows and not
  the whole directory.
  """
  def list_spaces(opts \\ []) do
    from(s in Space,
      where: is_nil(s.deleted_at),
      order_by: [asc: s.name]
    )
    |> SpaceScope.in_scope()
    |> named_like(Keyword.get(opts, :query, ""))
    |> paged(Keyword.get(opts, :limit), Keyword.get(opts, :offset, 0))
    |> Repo.all()
  end

  @doc "How many live spaces the directory holds, under the filter it is showing."
  def count_listed_spaces(opts \\ []) do
    from(s in Space, where: is_nil(s.deleted_at), select: count(s.id))
    |> SpaceScope.in_scope()
    |> named_like(Keyword.get(opts, :query, ""))
    |> Repo.one()
  end

  @doc """
  Narrows a `Space` query to the spaces whose name or key matches `term`.

  Public because the shell's space switcher runs the same search under the
  reader's permissions: the menu and the directory must agree on what "LOAD01"
  finds.
  """
  def named_like(queryable, blank) when blank in [nil, ""], do: queryable

  def named_like(queryable, term) do
    pattern = like_pattern(term)

    where(queryable, [s], like_ci(s.name, ^pattern) or like_ci(s.key, ^pattern))
  end

  @doc """
  Pages `queryable` at `count` rows, or not at all when no count was asked for.

  `LIMIT NULL` is "no limit" in Postgres and a datatype mismatch in SQLite, and
  a caller that wants every row is the common case. Not asking is what both
  engines agree on.
  """
  def maybe_limit(queryable, nil), do: queryable

  def maybe_limit(queryable, count) when is_integer(count) and count >= 0,
    do: maybe_page(queryable, limit: count)

  # A page has two halves, and they travel together: `OFFSET` without `LIMIT` is
  # legal in Postgres and a syntax error in SQLite, and an offset is only ever
  # asked for by a caller that is paging. No page asked for is no clause at all.
  defp maybe_page(queryable, opts) do
    case Keyword.get(opts, :limit) do
      nil ->
        queryable

      count when is_integer(count) and count >= 0 ->
        queryable
        |> limit(^count)
        |> offset(^(Keyword.get(opts, :offset, 0) || 0))
    end
  end

  # The same narrowing for a list of pages: the title is what an operator reads,
  # and the space key is what they remember.
  defp titled_like(queryable, blank) when blank in [nil, ""], do: queryable

  defp titled_like(queryable, term) do
    pattern = like_pattern(term)

    where(queryable, [p, s], like_ci(p.title, ^pattern) or like_ci(s.key, ^pattern))
  end

  # What a reader types is text, not a pattern: `%` and `_` in it mean the
  # characters they typed.
  defp like_pattern(term) do
    "%" <> String.replace(term, ["\\", "%", "_"], &("\\" <> &1)) <> "%"
  end

  def get_space_by_key(key) when is_binary(key) do
    key = String.upcase(key)

    Repo.one(from s in Space, where: s.key == ^key and is_nil(s.deleted_at))
  end

  def find_space(key) do
    case get_space_by_key(key) do
      nil -> {:error, :not_found}
      space -> {:ok, space}
    end
  end

  @doc "A mirrored space by its local id (subscriptions and jobs point at it)."
  def find_space_by_id(id) when is_integer(id) do
    case Repo.get(Space, id) do
      nil -> {:error, :not_found}
      space -> {:ok, space}
    end
  end

  @doc """
  A page by its local id.

  Subscriptions and notifications point at `page.id`, not at Confluence's id —
  `find_page/1` looks up the mirrored identity and would answer no for a local
  id that happens to match another page's Confluence id.
  """
  def find_page_by_local_id(id) when is_integer(id) do
    case Repo.get(Page, id) do
      nil -> {:error, :not_found}
      page -> {:ok, page}
    end
  end

  def get_space!(key) do
    get_space_by_key(key) || raise Ecto.NoResultsError, queryable: Space
  end

  def upsert_space(attrs) do
    key = Space.normalise_key(attrs.key)
    space = Repo.get_by(Space, key: key) || %Space{}

    space
    |> Space.changeset(attrs)
    |> revive_space()
    |> Repo.insert_or_update()
  end

  @doc """
  The address of a space that is already a row, written again when the site
  names a different one.

  A space's row is made once, when the site is first listed, and a run only
  writes the spaces it has never seen. So a workspace re-pointed at another
  address of the same wiki kept saying where its spaces used to live — the same
  staleness `Sync.readdress/3` fixes for pages, and the same reason: an address
  belongs to the install that answered, not to the content.

  One column, and only when it differs: a space's freshness is when its pages
  were listed, which this does not touch.
  """
  @spec refresh_space_address(Space.t(), String.t() | nil) :: :ok
  def refresh_space_address(%Space{external_url: same}, url)
      when url in [nil, ""] or url == same,
      do: :ok

  def refresh_space_address(%Space{id: id}, url) when is_binary(url) do
    from(s in Space, where: s.id == ^id)
    |> Repo.update_all(set: [external_url: url])

    :ok
  end

  @doc """
  Spaces with their page counts, for the home page and admin dashboard.

  Counting every space's pages is a pass over the pages table, so the answer is
  remembered until the content moves (see `Mirror.Counters`).
  """
  def spaces_with_counts do
    Counters.fetch(:spaces_with_counts, fn ->
      from(s in Space,
        left_join: p in assoc(s, :pages),
        where: is_nil(s.deleted_at) and is_nil(p.deleted_at),
        group_by: s.id,
        order_by: [asc: s.name],
        select: {s, count(p.id)}
      )
      |> Repo.all()
    end)
  end

  # ---------------------------------------------------------------------------
  # Search
  # ---------------------------------------------------------------------------

  @doc """
  The filters a search request names, or `:nothing` when it names none.

  The v1 API refuses `:nothing` rather than answering it: an empty result would
  read as "the mirror holds no such page", which is not what a request that
  names no query means.
  """
  @spec search_request(map()) :: {:ok, map()} | :nothing
  def search_request(params) do
    filters = Search.Filters.normalise(params)

    if Search.Filters.empty?(filters), do: :nothing, else: {:ok, filters}
  end

  @doc "Structured search: the reader's filters, answered as ranked pages."
  defdelegate search_structured(params, opts \\ []), to: Search, as: :structured

  @doc "Raw CQL, for the Confluence-compatible endpoint and the mirror's own macros."
  defdelegate search_cql(query, opts \\ []), to: Search, as: :search

  # ---------------------------------------------------------------------------
  # Permissions
  # ---------------------------------------------------------------------------

  @doc """
  Whether anything in the mirror is restricted.

  Two existence checks, remembered until the content moves. They answer the
  question a screen asks before it decides whether a per-reader query is needed
  at all: with no space permissions and no page restrictions, every reader sees
  every page.
  """
  def any_permissions? do
    Counters.fetch(:permissions?, fn ->
      Repo.exists?(from(c in SpacePermission, select: 1, limit: 1)) or
        Repo.exists?(from(r in PageRestriction, select: 1, limit: 1))
    end)
  end

  @doc """
  Whether a personal space is mirrored.

  A personal space belongs to one person and is invisible to everybody else even
  though it usually carries no permissions at all, so "nothing is restricted
  here" is not the same question as "everybody sees the same content".
  """
  def any_personal_spaces? do
    Counters.fetch(:personal_spaces?, fn ->
      Repo.exists?(
        from(s in Space,
          where: s.type == "personal" and is_nil(s.deleted_at),
          select: 1,
          limit: 1
        )
      )
    end)
  end

  @doc """
  The rows that decide who may read a space, as the last sync read them plus
  whatever an administrator decided here.

  A row is one of three things, told apart by its overlay marker: the site's
  (`granted_by_id` and `revoked_by_id` both null), a grant here
  (`granted_by_id`), or a removal here (`revoked_by_id`). Empty means the space
  is open — except that a removal row is what stops a reader, so a space whose
  only rows are removals is closed rather than open.
  """
  def space_permissions(space_id) do
    from(c in SpacePermission,
      where: c.space_id == ^space_id and c.operation == "read",
      select: %{
        subject_type: c.subject_type,
        subject_key: c.subject_key,
        granted_by_id: c.granted_by_id,
        revoked_by_id: c.revoked_by_id
      }
    )
    |> Repo.all()
  end

  @doc """
  Who may read a space, as the last sync read it — what the admin's space page
  shows: groups, people, whether anonymous readers are included, and whose
  personal space it is.

  A user subject is stored under every identifier Confluence named it by (the
  account id and, when shared, the e-mail), so people are answered once per
  account where the mirror knows one. A personal space usually has no
  permission rows at all, so its owner is answered here rather than left to look
  like an open space.
  """
  def space_grants(%{id: space_id} = space) do
    space_id |> space_permissions() |> grants(space)
  end

  @doc """
  Who may read a page on top of its space: a page with read restrictions is
  readable only by the subjects listed here, whatever the space allows.
  """
  def page_grants(%Page{} = page) do
    from(r in PageRestriction,
      where: r.page_id == ^page.id and r.operation == "read",
      select: %{
        subject_type: r.subject_type,
        subject_key: r.subject_key,
        granted_by_id: r.granted_by_id,
        revoked_by_id: r.revoked_by_id
      }
    )
    |> Repo.all()
    |> grants(page.space)
  end

  @doc """
  The pages in a space that carry their own restrictions, with how many subjects
  narrow each — the questions the space view cannot answer.

  Bounded like every other list on a screen: a space can have thousands of
  pages, and the ones that are narrowed are the ones worth naming.
  """
  def restricted_pages(space_id, opts \\ []) do
    from(p in Page,
      join: r in PageRestriction,
      on: r.page_id == p.id,
      where:
        p.space_id == ^space_id and p.type == "page" and is_nil(p.deleted_at) and
          r.operation == "read",
      group_by: p.id,
      order_by: [asc: p.title],
      limit: ^Keyword.get(opts, :limit, 20),
      select: {p, count(r.id)}
    )
    |> Repo.all()
  end

  # One shape for "who may read this", whether the rows came from a space's
  # permissions, a page's restrictions or nothing at all.
  #
  # The site's rows and the mirror's own are answered apart: an administrator
  # checking the mirror against Confluence has to be able to tell "the space says
  # this" from "we added that" or "we took that away".
  #
  # `personal` is the narrowing that has no rows: a personal space belongs to one
  # account, and an empty permission table there means "one reader", not "open".
  # `narrowed?` is the question a screen asks before it says "open": any row at
  # all narrows, and so does a removal, because a space whose readers were all
  # taken away is closed, not open to everybody.
  defp grants(subjects, space) do
    synced = Enum.filter(subjects, &synced_row?/1)
    granted = Enum.filter(subjects, &granted_row?/1)
    removed = Enum.filter(subjects, &removed_row?/1)
    personal = personal_owner(space)

    %{
      groups:
        synced
        |> Enum.filter(&(&1.subject_type == "group"))
        |> Enum.map(& &1.subject_key)
        |> Enum.uniq()
        |> Enum.sort(),
      users: user_grants(synced),
      anonymous: Enum.any?(synced, &(&1.subject_type == "anonymous")),
      personal: personal,
      synced?: synced != [],
      granted: with_accounts(granted),
      removed: with_accounts(removed),
      narrowed?: subjects != [] or personal != nil
    }
  end

  defp synced_row?(%{granted_by_id: nil, revoked_by_id: nil}), do: true
  defp synced_row?(_subject), do: false

  defp granted_row?(%{granted_by_id: id}), do: not is_nil(id)
  defp granted_row?(_subject), do: false

  defp removed_row?(%{revoked_by_id: id}), do: not is_nil(id)
  defp removed_row?(_subject), do: false

  # The overlay rows, with the name a screen wants to show for a person.
  defp with_accounts([]), do: []

  defp with_accounts(rows) do
    accounts = user_grants(Enum.filter(rows, &(&1.subject_type == "user")))

    Enum.map(rows, fn row ->
      case Enum.find(accounts, &(&1.key == row.subject_key)) do
        nil -> row
        account -> Map.put(row, :label, account.label)
      end
    end)
  end

  @doc """
  The account id a personal space belongs to, or nil for an ordinary space.

  A personal space's key is `~` and its owner's account id; `Authorization`
  enforces that, and this is the same fact spelled for a screen.
  """
  def personal_owner(%{type: "personal", key: key}) when is_binary(key),
    do: key |> String.trim_leading("~") |> String.downcase()

  def personal_owner(_space), do: nil

  @doc """
  Whether anything narrows this space at all — rows of any kind, or being
  somebody's own.

  The question a screen asks before it says "open", because an empty permission
  table on a personal space means one reader, not everybody, and a table whose
  readers were all removed means nobody.
  """
  def narrowed?(grants), do: grants.narrowed?

  @doc """
  How access is reported for a page of spaces: subject counts per space, in one
  statement rather than one per row.

  A space the answer does not name has no mirrored permissions, which means
  nothing narrows it — the screen can say that in a word instead of drawing an
  empty list next to "everybody can read this". A space named only by removals is
  narrowed to nobody, so the summary carries those apart from the readers who
  may still open it.
  """
  def space_access_by(space_ids) when is_list(space_ids) do
    from(p in SpacePermission,
      where: p.operation == "read" and p.space_id in ^space_ids,
      select: {p.space_id, p.subject_type, p.subject_key, p.revoked_by_id}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_id, type, key, revoked} ->
      %{subject_type: type, subject_key: key, removed?: not is_nil(revoked)}
    end)
    |> Map.new(fn {space_id, subjects} -> {space_id, access_summary(subjects)} end)
  end

  defp access_summary(subjects) do
    readers = Enum.reject(subjects, & &1.removed?)

    %{
      groups:
        readers
        |> Enum.filter(&(&1.subject_type == "group"))
        |> Enum.map(& &1.subject_key)
        |> Enum.uniq()
        |> length(),
      users:
        readers
        |> Enum.filter(&(&1.subject_type == "user"))
        |> Enum.map(& &1.subject_key)
        |> Enum.uniq()
        |> length(),
      anonymous: Enum.any?(readers, &(&1.subject_type == "anonymous")),
      removed: length(subjects) - length(readers)
    }
  end

  # No row names a person, so no account has to be looked up: the screen asks
  # this once per level and the budget counts statements.
  defp user_grants([]), do: []

  defp user_grants(subjects) do
    keys = for %{subject_type: "user", subject_key: key} <- subjects, do: key

    accounts =
      from(u in User,
        where: u.confluence_account_id in ^keys or fragment("lower(?)", u.email) in ^keys,
        select: {u.confluence_account_id, u.email, u.display_name}
      )
      |> Repo.all()

    keys
    |> Enum.uniq()
    |> Enum.map(fn key ->
      case Enum.find(accounts, fn {id, email, _name} -> key in [id, email] end) do
        {_id, email, name} -> %{key: key, label: name || email, account?: true}
        nil -> %{key: key, label: key, account?: false}
      end
    end)
    |> Enum.uniq_by(& &1.key)
  end

  @doc """
  The readers this mirror added to a space, apart from the ones the sync read.

  A grant is a `space_permissions` row with `granted_by_id` set: one table, so
  every access rule sees it without learning a second concept, and a marker, so a
  screen can say which rows are the site's and which are ours.
  """
  def space_grants_here(%{id: space_id}) do
    from(p in SpacePermission,
      where: p.space_id == ^space_id and p.operation == "read" and not is_nil(p.granted_by_id),
      order_by: [asc: p.subject_type, asc: p.subject_key]
    )
    |> Repo.all()
  end

  @doc """
  Lets one more reader into a space the site narrows — the mirror's own decision.

  A user is named by a key the mirror knows (an account id or an e-mail), a group
  by a name the sync has read; nothing is invented here. Only an administrator may
  grant, and the grant is in the audit log. An open space is refused: there is
  nothing to widen, and a row there would read as "this is what narrows it".
  """
  def grant_space_access(space, subject_type, subject_key, actor)
      when subject_type in ["user", "group"] and is_binary(subject_key) do
    with :ok <- authorize_grant(actor),
         :ok <- refuse_open_space(space),
         :ok <- refuse_unknown(subject_type, subject_key),
         {:ok, row} <- insert_grant(space, subject_type, subject_key, actor) do
      Audit.log(actor, SpacePermission.audit_event_granted(row, space.key))
      {:ok, row}
    end
  end

  @doc "Takes that reader away again, on the same authority."
  def revoke_space_access(space, subject_type, subject_key, actor) do
    with :ok <- authorize_grant(actor),
         %SpacePermission{} = row <- find_grant(space, subject_type, subject_key) do
      {:ok, removed} = Repo.delete(row)
      Audit.log(actor, SpacePermission.audit_event_revoked(removed, space.key))
      {:ok, removed}
    else
      nil -> {:error, :not_granted}
      error -> error
    end
  end

  @doc """
  Stops an identity the site lists from reading this space — the mirror's own
  decision, made the other way round from a grant.

  The site's row is not deleted: it becomes a removal row, so the next run
  neither loses the decision nor puts the reader back. Only an identity the site
  actually lists can be removed — taking away a reader who was never named here
  would be a decision about nothing. A removal is in the audit log.
  """
  def remove_space_reader(space, subject_type, subject_key, actor) do
    with :ok <- authorize_grant(actor),
         %SpacePermission{} = row <-
           find_synced_row(SpacePermission, :space_id, space.id, subject_type, subject_key),
         {:ok, removed} <- mark_removed(row, actor) do
      Audit.log(actor, SpacePermission.audit_event_removed(removed, space.key))
      {:ok, removed}
    else
      nil -> {:error, :not_listed}
      error -> error
    end
  end

  @doc "Lets a reader the site lists back in, undoing a removal made here."
  def restore_space_reader(space, subject_type, subject_key, actor) do
    with :ok <- authorize_grant(actor),
         %SpacePermission{} = row <-
           find_removal(SpacePermission, :space_id, space.id, subject_type, subject_key),
         {:ok, restored} <- unmark_removed(row) do
      Audit.log(actor, SpacePermission.audit_event_restored(restored, space.key))
      {:ok, restored}
    else
      nil -> {:error, :not_removed}
      error -> error
    end
  end

  defp find_grant(space, subject_type, subject_key) do
    Repo.one(
      from p in SpacePermission,
        where:
          p.space_id == ^space.id and p.operation == "read" and
            p.subject_type == ^subject_type and p.subject_key == ^subject_key and
            not is_nil(p.granted_by_id)
    )
  end

  defp insert_grant(space, subject_type, subject_key, actor) do
    %SpacePermission{}
    |> SpacePermission.changeset(%{
      space_id: space.id,
      operation: "read",
      subject_type: subject_type,
      subject_key: subject_key,
      granted_by_id: granted_by_id(actor)
    })
    |> Repo.insert()
  end

  defp granted_by_id({:user, %User{id: id}}), do: id
  defp granted_by_id(_actor), do: nil

  # The site's own row, at either level: neither overlay marker is set.
  defp find_synced_row(SpacePermission, :space_id, id, subject_type, subject_key),
    do:
      granted_row(from(c in SpacePermission, where: c.space_id == ^id), subject_type, subject_key)

  defp find_synced_row(PageRestriction, :page_id, id, subject_type, subject_key),
    do:
      granted_row(from(r in PageRestriction, where: r.page_id == ^id), subject_type, subject_key)

  # The row the site wrote: a read grant nobody in the mirror has marked.
  defp granted_row(query, subject_type, subject_key) do
    query
    |> where([r], r.operation == "read")
    |> where([r], r.subject_type == ^subject_type)
    |> where([r], r.subject_key == ^subject_key)
    |> where([r], is_nil(r.granted_by_id))
    |> where([r], is_nil(r.revoked_by_id))
    |> Repo.one()
  end

  defp find_removal(SpacePermission, :space_id, id, subject_type, subject_key),
    do:
      removed_row(from(c in SpacePermission, where: c.space_id == ^id), subject_type, subject_key)

  defp find_removal(PageRestriction, :page_id, id, subject_type, subject_key),
    do:
      removed_row(from(r in PageRestriction, where: r.page_id == ^id), subject_type, subject_key)

  # The row the mirror already marked as removed.
  defp removed_row(query, subject_type, subject_key) do
    query
    |> where([r], r.operation == "read")
    |> where([r], r.subject_type == ^subject_type)
    |> where([r], r.subject_key == ^subject_key)
    |> where([r], not is_nil(r.revoked_by_id))
    |> Repo.one()
  end

  # The row becomes the mirror's own: still the subject the site names, now with
  # the mark that says we are the ones refusing them.
  defp mark_removed(row, actor) do
    row
    |> Ecto.Changeset.change(granted_by_id: nil, revoked_by_id: granted_by_id(actor))
    |> Repo.update()
  end

  # Back to the site's row: the next run replaces it with what the site says,
  # which is exactly what a restored reader should get.
  defp unmark_removed(row) do
    row |> Ecto.Changeset.change(revoked_by_id: nil) |> Repo.update()
  end

  # The same question administration asks, asked here so no surface can bypass it
  # by calling the context directly.
  defp authorize_grant({:user, %User{} = actor}) do
    if ConfluencePhxMirror.Accounts.Admins.admin?(actor), do: :ok, else: {:error, :not_authorized}
  end

  defp authorize_grant(_actor), do: {:error, :not_authorized}

  # A grant adds a reader to a space that is narrowed. On an open space it would be
  # a row that reads like a restriction and narrows nothing.
  defp refuse_open_space(%{id: space_id}) do
    if space_permissions(space_id) == [], do: {:error, :space_is_open}, else: :ok
  end

  defp refuse_unknown("user", subject_key) do
    if identity_known?([subject_key]), do: :ok, else: {:error, :unknown_identity}
  end

  defp refuse_unknown("group", subject_key) do
    if subject_key in synced_group_names(), do: :ok, else: {:error, :unknown_group}
  end

  @doc "Replaces what we know about who may read a space."
  def replace_space_permissions(%Space{} = space, permissions) do
    replace_subjects(SpacePermission, :space_id, space.id, permissions)
  end

  @doc "Subjects that may read a page; empty means it is unrestricted."
  def page_restrictions(confluence_id) do
    from(r in PageRestriction,
      join: p in Page,
      on: p.id == r.page_id,
      where: p.confluence_id == ^confluence_id and r.operation == "read",
      select: %{
        subject_type: r.subject_type,
        subject_key: r.subject_key,
        granted_by_id: r.granted_by_id,
        revoked_by_id: r.revoked_by_id
      }
    )
    |> Repo.all()
  end

  @doc """
  Lets one more reader onto a page the site restricted — the mirror's own
  decision, on the same authority and the same rules as a space: an
  administrator, a subject the mirror knows, and a page that is already narrowed.
  """
  def grant_page_access(%Page{} = page, subject_type, subject_key, actor)
      when subject_type in ["user", "group"] and is_binary(subject_key) do
    with :ok <- authorize_grant(actor),
         :ok <- refuse_unrestricted_page(page),
         :ok <- refuse_unknown(subject_type, subject_key),
         {:ok, row} <- insert_restriction(page, subject_type, subject_key, actor) do
      Audit.log(actor, PageRestriction.audit_event_granted(row, page.title))
      {:ok, row}
    end
  end

  @doc "Takes that reader off the page again."
  def revoke_page_access(%Page{} = page, subject_type, subject_key, actor) do
    with :ok <- authorize_grant(actor),
         %PageRestriction{} = row <- find_restriction(page, subject_type, subject_key) do
      {:ok, removed} = Repo.delete(row)
      Audit.log(actor, PageRestriction.audit_event_revoked(removed, page.title))
      {:ok, removed}
    else
      nil -> {:error, :not_granted}
      error -> error
    end
  end

  @doc """
  Stops an identity the site lists on a page from reading it here, the way
  `remove_space_reader/4` does for a space: the site's row stays, marked as the
  mirror's refusal, and the next run leaves it alone.
  """
  def remove_page_reader(%Page{} = page, subject_type, subject_key, actor) do
    with :ok <- authorize_grant(actor),
         %PageRestriction{} = row <-
           find_synced_row(PageRestriction, :page_id, page.id, subject_type, subject_key),
         {:ok, removed} <- mark_removed(row, actor) do
      Audit.log(actor, PageRestriction.audit_event_removed(removed, page.title))
      {:ok, removed}
    else
      nil -> {:error, :not_listed}
      error -> error
    end
  end

  @doc "Lets a reader the site lists back onto the page, undoing a removal here."
  def restore_page_reader(%Page{} = page, subject_type, subject_key, actor) do
    with :ok <- authorize_grant(actor),
         %PageRestriction{} = row <-
           find_removal(PageRestriction, :page_id, page.id, subject_type, subject_key),
         {:ok, restored} <- unmark_removed(row) do
      Audit.log(actor, PageRestriction.audit_event_restored(restored, page.title))
      {:ok, restored}
    else
      nil -> {:error, :not_removed}
      error -> error
    end
  end

  defp find_restriction(page, subject_type, subject_key) do
    Repo.one(
      from r in PageRestriction,
        where:
          r.page_id == ^page.id and r.operation == "read" and
            r.subject_type == ^subject_type and r.subject_key == ^subject_key and
            not is_nil(r.granted_by_id)
    )
  end

  defp insert_restriction(page, subject_type, subject_key, actor) do
    %PageRestriction{}
    |> PageRestriction.changeset(%{
      page_id: page.id,
      operation: "read",
      subject_type: subject_type,
      subject_key: subject_key,
      granted_by_id: granted_by_id(actor)
    })
    |> Repo.insert()
  end

  # A grant adds a reader to a page that is narrowed. On an unrestricted page it
  # would be the row that restricts it — the opposite of what it says.
  defp refuse_unrestricted_page(page) do
    if page_restriction_rows(page.id) == [], do: {:error, :page_is_open}, else: :ok
  end

  defp page_restriction_rows(page_id) do
    from(r in PageRestriction, where: r.page_id == ^page_id and r.operation == "read")
    |> Repo.all()
  end

  @doc "Replaces what we know about who may read a page."
  def replace_page_restrictions(%Page{} = page, restrictions) do
    replace_subjects(PageRestriction, :page_id, page.id, restrictions)
  end

  # The sync replaces the rows it wrote and nothing else. A row an administrator
  # granted or removed here outlives every run — that is the point of the
  # overlay — and a target the site opens again has neither anything to widen nor
  # anything to take away, so its overlay rows go: neither may be the reason a
  # page or a space is narrowed.
  #
  # A subject the site still lists but an administrator removed here is not
  # written back, or the two rows would fight over the same unique key. Anything
  # else the site names is written even if a grant already holds that key
  # (`on_conflict: :nothing`), because a grant and the site agreeing is not an
  # error.
  defp replace_subjects(schema, foreign_key, id, subjects) do
    queryable = subject_scope(schema, foreign_key, id)

    Repo.transaction(fn ->
      wipe_overlay? = subjects == []

      Repo.delete_all(
        from c in queryable,
          where: (is_nil(c.granted_by_id) and is_nil(c.revoked_by_id)) or ^wipe_overlay?
      )

      insert_subjects(schema, foreign_key, id, reject_removed(subjects, removed_keys(queryable)))
    end)
  end

  defp subject_scope(SpacePermission, :space_id, space_id) do
    from(c in SpacePermission, where: c.space_id == ^space_id)
  end

  defp subject_scope(PageRestriction, :page_id, page_id) do
    from(r in PageRestriction, where: r.page_id == ^page_id)
  end

  defp removed_keys(queryable) do
    from(c in queryable,
      where: not is_nil(c.revoked_by_id),
      select: {c.subject_type, c.subject_key}
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp reject_removed(subjects, removed) do
    if MapSet.size(removed) == 0 do
      subjects
    else
      Enum.reject(subjects, fn subject ->
        MapSet.member?(removed, {to_string(subject.subject_type), subject.subject_key || ""})
      end)
    end
  end

  defp insert_subjects(schema, foreign_key, id, subjects) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    rows =
      subjects
      |> Enum.map(fn subject ->
        %{
          foreign_key => id,
          operation: "read",
          subject_type: to_string(subject.subject_type),
          subject_key: subject.subject_key,
          inserted_at: now,
          updated_at: now
        }
      end)
      |> Enum.uniq_by(&{&1.operation, &1.subject_type, &1.subject_key})

    if rows == [], do: 0, else: Repo.insert_all(schema, rows, on_conflict: :nothing)
  end

  # ---------------------------------------------------------------------------
  # Group membership
  # ---------------------------------------------------------------------------

  @doc """
  Groups the mirrored content refers to: the subjects of page restrictions and
  space permissions. These are the groups whose membership decides access, so
  these are the ones a sync has to keep current.

  Returns `{name, key}` pairs; the key is the case-insensitive match form.
  """
  def referenced_groups do
    from(r in PageRestriction, where: r.subject_type == "group", select: r.subject_key)
    |> union(^from(p in SpacePermission, where: p.subject_type == "group", select: p.subject_key))
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&{&1, GroupMember.key(&1)})
    |> Enum.uniq_by(&elem(&1, 1))
  end

  @doc """
  Members Confluence reported for a group, ordered by display name.

  `:limit` bounds the answer: a group can be the whole staff, and a screen that
  asked for all of it would draw a page nobody can read.
  """
  def group_members(group, opts \\ []) do
    key = GroupMember.key(group)

    from(m in GroupMember,
      where: m.group_key == ^key,
      order_by: [asc: m.display_name, asc: m.subject_key]
    )
    |> paged(Keyword.get(opts, :limit), 0)
    |> Repo.all()
  end

  @doc """
  Every mirrored group with its member count, for the admin screen.

  What an audit asks of a group is more than its size, so each row also says
  whether the group decides anything: `decides_access?` when a space permission
  or a page restriction names it (its members can read what it grants), and
  `admin?` when the deployment's admin groups name it (its members administer
  this mirror). `read_at` is when the newest of its membership rows was written,
  which is how old the answer is.

  `:query` narrows by name, `:limit` and `:offset` page the answer in the
  database, and `:key` asks for one group.
  """
  def group_catalogue(opts \\ []) do
    access = MapSet.new(referenced_groups(), &elem(&1, 1))
    admins = admin_group_keys()

    opts
    |> groups_query()
    |> order_by([m], asc: m.group_key)
    |> paged(Keyword.get(opts, :limit), Keyword.get(opts, :offset, 0))
    |> Repo.all()
    |> Enum.map(fn {name, key, members, read_at} ->
      %{
        name: name,
        key: key,
        members: members,
        read_at: read_at,
        decides_access?: MapSet.member?(access, key),
        admin?: MapSet.member?(admins, key)
      }
    end)
  end

  @doc "How many groups the sync has read a member for."
  def count_groups(opts \\ []) do
    from(m in GroupMember)
    |> group_matching(Keyword.get(opts, :query))
    |> group_keyed(Keyword.get(opts, :key))
    |> select([m], m.group_key)
    |> distinct(true)
    |> subquery()
    |> select([g], count())
    |> Repo.one()
  end

  @doc "One group's catalogue row, or `nil` when no sync has read a member for it."
  def group(group_name) do
    key = GroupMember.key(group_name)

    key
    |> then(&group_catalogue(key: &1))
    |> List.first()
  end

  defp groups_query(opts) do
    from(m in GroupMember,
      select: {m.group_name, m.group_key, count(m.id), max(m.updated_at)}
    )
    |> group_matching(Keyword.get(opts, :query))
    |> group_keyed(Keyword.get(opts, :key))
    |> group_by([m], [m.group_key, m.group_name])
  end

  defp group_matching(query, blank) when blank in [nil, ""], do: query

  defp group_matching(query, term) do
    pattern = "%" <> (term |> to_string() |> String.trim() |> String.downcase()) <> "%"

    where(query, [m], fragment("lower(?) like ?", m.group_name, ^pattern))
  end

  defp group_keyed(query, nil), do: query

  defp group_keyed(query, key) do
    where(query, [m], m.group_key == ^GroupMember.key(key))
  end

  defp admin_group_keys do
    for name <- ConfluencePhxMirror.Accounts.Admins.admin_groups(),
        into: MapSet.new(),
        do: GroupMember.key(name)
  end

  @doc """
  What one group grants: the spaces whose permissions name it, and the pages
  restricted to it — each with what the mirror did about that row.

  `:site` is a grant the sync read; `:granted_here` is one an administrator
  added on top of it, and `:revoked_here` is a grant the site still lists that
  an administrator took away here. An audit that showed only the first would
  answer a question nobody asked.
  """
  def group_access(group_name) do
    key = GroupMember.key(group_name)

    %{spaces: group_spaces(key), pages: group_pages(key)}
  end

  defp group_spaces(key) do
    from(sp in SpacePermission,
      join: s in assoc(sp, :space),
      where: sp.subject_type == "group" and sp.subject_key == ^key,
      order_by: [asc: s.key],
      select: {s.key, s.name, sp.operation, sp.granted_by_id, sp.revoked_by_id}
    )
    |> Repo.all()
    |> Enum.map(fn {space_key, name, operation, granted, revoked} ->
      %{key: space_key, name: name, operation: operation, source: source(granted, revoked)}
    end)
  end

  defp group_pages(key) do
    from(r in PageRestriction,
      join: p in assoc(r, :page),
      join: s in assoc(p, :space),
      where: r.subject_type == "group" and r.subject_key == ^key,
      where: is_nil(p.deleted_at),
      order_by: [asc: p.title],
      select: {s.key, p.confluence_id, p.title, r.granted_by_id, r.revoked_by_id}
    )
    |> Repo.all()
    |> Enum.map(fn {space_key, confluence_id, title, granted, revoked} ->
      %{
        space: space_key,
        confluence_id: confluence_id,
        title: title,
        source: source(granted, revoked)
      }
    end)
  end

  defp source(nil, nil), do: :site
  defp source(_granted, nil), do: :granted_here
  defp source(_granted, _revoked), do: :revoked_here

  @doc """
  Replaces what we know about one group's membership with what Confluence just
  said. A member who left the group disappears here, which is the point.

  A read that names the members already stored writes nothing. Deleting and
  re-inserting identical rows would lock every row of the group for a change
  that is not one — and two reads of the same unchanged site, which is what a
  test run or an overlap of a scheduled and a pressed sync does, then hold what
  the other waits for: `deadlock detected` on rows neither of them changed.

  This is the group-first direction: "who is in this group". Confluence Cloud
  no longer answers it, so live sites learn membership the other way round —
  see `replace_subject_groups/2`.
  """
  def replace_group_members(group_name, members) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    group_key = GroupMember.key(group_name)

    rows =
      members
      |> Enum.map(&member_row(&1, group_name, group_key, now))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.subject_key)

    Repo.transaction(fn ->
      if members_changed?(group_key, rows) do
        Repo.delete_all(from m in GroupMember, where: m.group_key == ^group_key)

        if rows != [], do: Repo.insert_all(GroupMember, rows)
      end

      length(rows)
    end)
  end

  # Whether what the site just said differs from what is stored, in anything but
  # the time it was read. `seen_in` is left out on purpose: it says which read
  # wrote a row, and a row that is still true does not need a new one.
  defp members_changed?(group_key, rows) do
    stored =
      from(m in GroupMember,
        where: m.group_key == ^group_key,
        select: {m.subject_key, m.email, m.account_id, m.display_name}
      )
      |> Repo.all()
      |> Enum.sort()

    named =
      rows
      |> Enum.map(&{&1.subject_key, &1.email, &1.account_id, &1.display_name})
      |> Enum.sort()

    stored != named
  end

  @doc """
  Writes one page of a group's membership, stamped with the read it belongs to.

  The streaming half of `replace_group_members/2`, for a site with a group of a
  hundred thousand people: the page is written as the site serves it, so no part
  of the mirror ever holds the whole membership.
  `forget_group_members_not_seen_in/2` then drops whoever the read did not name,
  which is what makes the read a replacement rather than an addition.
  """
  def put_group_members(group_name, members, seen_in) do
    group_key = GroupMember.key(group_name)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    rows =
      members
      |> Enum.map(&member_row(&1, group_name, group_key, now))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.subject_key)
      |> Enum.map(&Map.put(&1, :seen_in, seen_in))

    case rows do
      [] ->
        {:ok, 0}

      rows ->
        {written, _} =
          Repo.insert_all(GroupMember, rows,
            on_conflict:
              {:replace, [:group_name, :email, :account_id, :display_name, :updated_at, :seen_in]},
            conflict_target: [:group_key, :subject_key]
          )

        {:ok, written}
    end
  end

  @doc "Drops the members of a group this read did not name."
  def forget_group_members_not_seen_in(group_name, seen_in) do
    key = GroupMember.key(group_name)

    {deleted, _} =
      Repo.delete_all(
        from m in GroupMember,
          where: m.group_key == ^key and (is_nil(m.seen_in) or m.seen_in != ^seen_in)
      )

    deleted
  end

  defp member_row(member, group_name, group_key, now) do
    case GroupMember.subject_key(member) do
      nil ->
        nil

      subject_key ->
        %{
          group_name: group_name,
          group_key: group_key,
          subject_key: subject_key,
          email: Map.get(member, :email),
          account_id: Map.get(member, :account_id),
          display_name: Map.get(member, :display_name),
          inserted_at: now,
          updated_at: now
        }
    end
  end

  @doc """
  Replaces what we know about the groups one account belongs to.

  This is the person-first direction: "which groups is this account in", the
  only one Confluence Cloud still answers. Called once per identity the mirror
  knows, it keeps the same `group_members` rows the group-first direction
  writes, so access questions and the admin screen read them the same way.
  """
  def replace_subject_groups(identity, group_names) when is_map(identity) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    subject_key = GroupMember.subject_key(identity)

    rows =
      group_names
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq_by(&GroupMember.key/1)
      |> Enum.map(&subject_row(&1, identity, subject_key, now))

    case subject_key do
      nil ->
        {:ok, 0}

      key ->
        Repo.transaction(fn ->
          delete_subject_memberships(key, Map.get(identity, :account_id))
          if rows != [], do: Repo.insert_all(GroupMember, rows)
          length(rows)
        end)
    end
  end

  defp subject_row(group_name, identity, subject_key, now) do
    %{
      group_name: group_name,
      group_key: GroupMember.key(group_name),
      subject_key: subject_key,
      email: Map.get(identity, :email),
      account_id: Map.get(identity, :account_id),
      display_name: Map.get(identity, :display_name),
      inserted_at: now,
      updated_at: now
    }
  end

  # An account can be known by its e-mail on one run and by its account id on
  # another; both key its rows, so both are cleared.
  defp delete_subject_memberships(subject_key, nil) do
    Repo.delete_all(from m in GroupMember, where: m.subject_key == ^subject_key)
  end

  defp delete_subject_memberships(subject_key, account_id) do
    Repo.delete_all(
      from m in GroupMember,
        where: m.subject_key == ^subject_key or m.account_id == ^account_id
    )
  end

  @doc """
  What the mirror knows about one Confluence identity: the address a group
  listing gave us, and the name beside it.

  Group membership is the one place a Confluence address is written down — an
  account id on its own is not a mailbox — so an identity nobody has listed
  answers with no address. A row that carries one is the row to answer with,
  because the same person can be listed twice, once with and once without.
  """
  @spec identity_details(String.t()) :: %{
          account_id: String.t(),
          email: String.t() | nil,
          display_name: String.t() | nil
        }
  def identity_details(account_id) when is_binary(account_id) do
    key = String.downcase(account_id)

    row =
      from(m in GroupMember,
        where: m.account_id == ^account_id or m.subject_key == ^key,
        where: not is_nil(m.email) or not is_nil(m.display_name),
        order_by: [desc: not is_nil(m.email)],
        limit: 1,
        select: %{email: m.email, display_name: m.display_name}
      )
      |> Repo.one()

    %{account_id: account_id, email: row && row.email, display_name: row && row.display_name}
  end

  @doc """
  The state of the mirrored content, as three maxima: the newest page by id,
  the newest change to a page, and the newest change to a space or a file.

  Two calls with nothing written between them answer the same term, which is
  what makes it useful as "has anything moved?" — and each maximum is an index
  lookup, so asking costs one query and no table walk.
  """
  @spec content_state() :: %{
          page_id: integer() | nil,
          page_at: DateTime.t() | nil,
          space_at: DateTime.t() | nil,
          attachment_at: DateTime.t() | nil
        }
  def content_state do
    Repo.one(
      from p in Page,
        select: %{
          page_id: max(p.id),
          page_at: max(p.updated_at),
          space_at: fragment("(select max(updated_at) from spaces)"),
          attachment_at: fragment("(select max(updated_at) from attachments)")
        }
    )
  end

  @doc """
  The Confluence identities the mirrored content names: every page and comment
  author.

  This is the only user directory a Confluence Cloud mirror can have. The site
  does not list its users, and it stopped answering "who is in this group"; what
  it does answer is which groups one account belongs to, and what the content
  itself says is who wrote it.
  """
  def known_identities do
    from(p in Page,
      where: not is_nil(p.author_account_id),
      distinct: true,
      select: {p.author_account_id, p.author_name}
    )
    |> union_all(
      ^from(c in Comment,
        where: not is_nil(c.author_account_id),
        distinct: true,
        select: {c.author_account_id, c.author_name}
      )
    )
    |> Repo.all()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(fn {account_id, display_name} ->
      %{account_id: account_id, display_name: display_name}
    end)
  end

  @doc """
  The names the content and the last membership read have for these account ids.

  For a screen that already holds ids and needs words. An identity an account is
  linked to is often one the content never names as an author — a guest account
  from a permission — and the group list is the only place its name appears at
  all, which is why both are read.
  """
  @spec identity_names([String.t()]) :: %{String.t() => String.t()}
  def identity_names(account_ids) do
    ids = account_ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      from(p in Page,
        where: p.author_account_id in ^ids and not is_nil(p.author_name),
        distinct: true,
        select: {p.author_account_id, p.author_name}
      )
      |> union_all(
        ^from(c in Comment,
          where: c.author_account_id in ^ids and not is_nil(c.author_name),
          distinct: true,
          select: {c.author_account_id, c.author_name}
        )
      )
      |> union_all(
        ^from(m in GroupMember,
          where: m.account_id in ^ids and not is_nil(m.display_name),
          distinct: true,
          select: {m.account_id, m.display_name}
        )
      )
      |> Repo.all()
      |> Enum.reject(fn {_account_id, name} -> String.trim(name) == "" end)
      |> Map.new()
    end
  end

  @doc """
  The people Confluence's content names, each with the groups the last sync read
  — what the admin screen shows as the site's side of the story.

  A site can name a hundred thousand people, and the screen must not try to draw
  them all: `:limit` and `:offset` page the answer in the database, and the
  groups are read for that page only. Without a limit the whole list comes back,
  which is what tests and small sites want.

  `:query` is a term matched against the name Confluence shows and the account id
  the permissions name, because a list that size is searched rather than
  browsed.
  """
  def people(opts \\ []) do
    opts |> identities_page() |> with_groups()
  end

  @doc """
  A page of those people with how many there are — the two questions a pager
  asks, answered in one pass.

  "The people the content names" is a group-by over every page in the mirror, so
  asking it once for the rows and again for the total read the pages twice on
  every screen the numbers are drawn on. The total rides along with the page as
  `count(*) OVER ()`, which is the number of rows of the whole grouped set.

  A page past the end carries no rows, and therefore no total; that case asks for
  the count on its own rather than reporting nobody.
  """
  @spec people_page(keyword()) :: %{items: [map()], total: non_neg_integer()}
  def people_page(opts \\ []) do
    case identities_page_with_total(opts) do
      [] ->
        %{items: [], total: count_people(opts)}

      [%{total: total} | _] = page ->
        %{items: with_groups(Enum.map(page, &Map.delete(&1, :total))), total: total}
    end
  end

  @doc "How many people the content names, for the screen's \"of N\"."
  def count_people(opts \\ []) do
    identities_rows(opts)
    |> select([i], count(i.account_id, :distinct))
    |> Repo.one()
  end

  # The groups the last sync read, keyed by the person they belong to: a page's
  # worth of people costs one read, never one per person.
  defp with_groups(page) do
    groups = groups_by_subject(Enum.map(page, & &1.account_id))

    Enum.map(page, &Map.put(&1, :groups, Map.get(groups, &1.account_id, [])))
  end

  defp identities_page(opts) do
    identities_grouped(opts)
    |> select([i], %{account_id: i.account_id, display_name: max(i.display_name)})
    |> identities_order()
    |> paged(Keyword.get(opts, :limit), Keyword.get(opts, :offset, 0))
    |> Repo.all()
  end

  defp identities_page_with_total(opts) do
    identities_grouped(opts)
    |> select(
      [i],
      %{account_id: i.account_id, display_name: max(i.display_name), total: over(count())}
    )
    |> identities_order()
    |> paged(Keyword.get(opts, :limit), Keyword.get(opts, :offset, 0))
    |> Repo.all()
  end

  # One row per person, however often the content names them — and everybody the
  # site listed in a group counts as named. A group's membership is how a mirror
  # learns about the people who never authored anything: they are the readers
  # waiting to sign in, and an administrator links their identities before they
  # do.
  defp identities_rows(opts) do
    from(p in Page,
      where: not is_nil(p.author_account_id),
      select: %{account_id: p.author_account_id, display_name: p.author_name}
    )
    |> union_all(
      ^from(c in Comment,
        where: not is_nil(c.author_account_id),
        select: %{account_id: c.author_account_id, display_name: c.author_name}
      )
    )
    |> union_all(
      ^from(m in GroupMember,
        where: not is_nil(m.account_id),
        select: %{account_id: m.account_id, display_name: m.display_name}
      )
    )
    |> subquery()
    |> identities_matching(Keyword.get(opts, :query))
  end

  defp identities_grouped(opts), do: identities_rows(opts) |> group_by([i], i.account_id)

  # The name a person is drawn under: the greatest one the content gave them, and
  # the account id when no row had a name at all.
  defp identities_order(query) do
    order_by(query, [i], asc: coalesce(max(i.display_name), i.account_id))
  end

  # A name Confluence shows and an account id the permissions name are both
  # searched, case-insensitively, on the pattern the catalogs already use.
  defp identities_matching(query, blank) when blank in [nil, ""], do: query

  defp identities_matching(query, term) do
    pattern = "%" <> (term |> to_string() |> String.trim() |> String.downcase()) <> "%"

    where(
      query,
      [i],
      fragment("lower(coalesce(?, '')) like ?", i.display_name, ^pattern) or
        fragment("lower(?) like ?", i.account_id, ^pattern)
    )
  end

  @doc """
  The groups each of `account_ids` belongs to, keyed by the identity it was read
  under.

  A membership row is written under its e-mail when the site gave one and under
  its account id otherwise, so the key here is the account id when there is one:
  every caller has account ids, and keying by a lowercased address would answer
  "no groups" for a member who has both.

  Read once for a page of identities rather than once per row: a directory shows
  a group list beside every name, and fifty names would otherwise be fifty
  queries.
  """
  @spec groups_by_subject([String.t()]) :: %{String.t() => [String.t()]}
  def groups_by_subject([]), do: %{}

  def groups_by_subject(account_ids) do
    from(m in GroupMember,
      where: m.account_id in ^account_ids,
      select: {fragment("coalesce(?, ?)", m.account_id, m.subject_key), m.group_name}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  The group names the last sync actually wrote a member for.

  Not the same list as the configured admin groups: a site's group is called
  what the site calls it (`confluence-admins-dled`, not `confluence-admins`), so
  an empty admin panel on a synced mirror is a name that does not match, not a
  sync that never ran. This is the list that tells them apart.

  `:query` matches the name case-insensitively, and `:limit` bounds the answer —
  a site can have thousands of groups, and the screens that offer them show a
  window rather than the whole vocabulary.
  """
  def synced_group_names(opts \\ []) do
    from(m in GroupMember, distinct: true, select: m.group_name, order_by: m.group_name)
    |> matching_group(Keyword.get(opts, :query))
    |> bounded(Keyword.get(opts, :limit))
    |> Repo.all()
  end

  # The screen that asks for this asks on every keystroke and offers a window of
  # answers, so both the matching and the bound belong to the database: reading
  # every group name to filter it in a LiveView process is a slow synchronous
  # read that grows with the site.
  defp matching_group(query, term) when term in [nil, ""], do: query

  defp matching_group(query, term) do
    pattern = "%" <> (term |> to_string() |> String.trim() |> String.downcase()) <> "%"
    where(query, [m], fragment("lower(?) like ?", m.group_name, ^pattern))
  end

  defp bounded(query, nil), do: query
  defp bounded(query, count), do: limit(query, ^count)

  @doc """
  Whether any of `subject_keys` (a reader's e-mail and account id) belongs to
  one of `group_keys`. Group names are compared case-insensitively.

  Either list being empty is answered without asking the database: a
  deployment with no admin groups, and a reader with no identity, are both
  common, and this is called for every access question.
  """
  def member_of_any_group?(subject_keys, group_keys) do
    keys = Enum.map(group_keys, &GroupMember.key/1)
    subjects = Enum.reject(subject_keys, &is_nil/1)

    if keys == [] or subjects == [] do
      false
    else
      from(m in GroupMember,
        where: m.group_key in ^keys and m.subject_key in ^subjects,
        limit: 1,
        select: 1
      )
      |> Repo.exists?()
    end
  end

  @doc "Whether a reader belongs to one group."
  def member_of_group?(subject_keys, group_key) do
    member_of_any_group?(subject_keys, [group_key])
  end

  @doc """
  The Atlassian account ids the mirror knows: page authors and group members.

  This is the only list there is — Confluence Cloud has no API that enumerates
  a site's users — and it is what the sync asks about when it wants to know who
  the site has switched off.
  """
  @spec account_ids() :: [String.t()]
  def account_ids do
    from(p in Page,
      where: not is_nil(p.author_account_id),
      distinct: true,
      select: p.author_account_id
    )
    |> Repo.all()
  end

  @doc "Account ids Confluence reported for group members."
  @spec member_account_ids() :: [String.t()]
  def member_account_ids do
    from(m in GroupMember,
      where: not is_nil(m.account_id),
      distinct: true,
      select: m.account_id
    )
    |> Repo.all()
  end

  @doc "Names of the mirrored groups a reader belongs to, as Confluence spells them."
  def groups_of(subject_keys) do
    subjects = Enum.reject(subject_keys, &is_nil/1)

    from(m in GroupMember,
      where: m.subject_key in ^subjects,
      order_by: [asc: m.group_name],
      select: m.group_name
    )
    |> Repo.all()
    |> Enum.uniq()
  end

  @doc """
  Whether the sync has ever seen this identity on the mirrored site.
  There is no user directory to consult — Confluence Cloud does not list a
  site's users through the API — so "somebody of the site" means "the mirror has
  read about this person": a member of a group the content mentions, somebody a
  space permission or a page restriction names, or the author of a page or a
  comment. Authorship counts because the rule this mirror keeps is that whoever
  may read on Confluence may read here — an author is on the site even before a
  group or a permission has listed them. Mirror administrators are a separate
  question, answered by `ConfluencePhxMirror.Accounts.Admins`.

  Identities are matched case-insensitively, like the permission checks do.
  """
  @spec identity_known?([String.t() | nil]) :: boolean()
  def identity_known?(subject_keys) do
    subjects = subject_keys |> Enum.reject(&is_nil/1) |> Enum.map(&String.downcase/1)

    subjects != [] and (listed?(subjects) or authored?(subjects))
  end

  # A group the sync lists, or somebody a space permission or page restriction
  # names. `subject_key` is stored the way it is matched — a lower-cased address
  # or an account id — so this compares it as it stands: `lower(subject_key)`
  # would read every row of a group table that can hold half a million, and the
  # index on `subject_key` would be lost.
  defp listed?(subjects) do
    member? =
      from(m in GroupMember,
        where: m.subject_key in ^subjects or m.account_id in ^subjects,
        limit: 1,
        select: 1
      )

    space_named? =
      from(sp in SpacePermission,
        where:
          sp.subject_type == "user" and
            fragment("lower(?)", sp.subject_key) in ^subjects,
        limit: 1,
        select: 1
      )

    page_named? =
      from(r in PageRestriction,
        where: r.subject_type == "user" and fragment("lower(?)", r.subject_key) in ^subjects,
        limit: 1,
        select: 1
      )

    Repo.exists?(member?) or Repo.exists?(space_named?) or Repo.exists?(page_named?)
  end

  # The people the content itself names.
  defp authored?(subjects) do
    page =
      from(p in Page,
        where: fragment("lower(?)", p.author_account_id) in ^subjects,
        limit: 1,
        select: 1
      )

    comment =
      from(c in Comment,
        where: fragment("lower(?)", c.author_account_id) in ^subjects,
        limit: 1,
        select: 1
      )

    Repo.exists?(page) or Repo.exists?(comment)
  end

  @doc """
  Whether the site lists these people in any of these groups.

  An identity provider in front of the mirror may assert group names; the one
  thing the mirror can check about that claim is its own membership mirror. A
  group the site has never shown is not evidence, and neither is a group the
  site lists with somebody else in it — which is why the person is looked up
  inside the group, not the group on its own.
  """
  @spec members_of_asserted_groups?([String.t()], [String.t() | nil]) :: boolean()
  def members_of_asserted_groups?(group_names, subject_keys) do
    groups = group_names |> Enum.reject(&(&1 in [nil, ""])) |> Enum.map(&GroupMember.key/1)
    subjects = subject_keys |> Enum.reject(&is_nil/1) |> Enum.map(&GroupMember.key/1)

    if groups == [] or subjects == [] do
      false
    else
      from(m in GroupMember,
        where:
          fragment("lower(?)", m.group_name) in ^groups and
            fragment("lower(?)", m.subject_key) in ^subjects,
        limit: 1,
        select: 1
      )
      |> Repo.exists?()
    end
  end

  # ---------------------------------------------------------------------------
  # Pages
  # ---------------------------------------------------------------------------

  def list_pages(space_id, opts \\ []) do
    include_archived? = Keyword.get(opts, :include_archived, true)

    from(p in Page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at),
      order_by: [asc: p.title],
      preload: [:space]
    )
    |> maybe_exclude_archived(include_archived?)
    |> Repo.all()
  end

  defp maybe_exclude_archived(query, true), do: query
  defp maybe_exclude_archived(query, false), do: where(query, [p], p.status != "archived")

  def get_page!(confluence_id) do
    Repo.one!(
      from p in Page,
        where: p.confluence_id == ^confluence_id and is_nil(p.deleted_at),
        preload: [:space]
    )
  end

  def find_page(confluence_id) do
    case Repo.one(
           from p in Page,
             where: p.confluence_id == ^confluence_id and is_nil(p.deleted_at),
             preload: [:space]
         ) do
      nil -> {:error, :not_found}
      page -> {:ok, page}
    end
  end

  @doc """
  Pages an operator can name: the title they read, or the space key they remember.

  The admin playground asks it to turn "words from a title" into a page to try a
  plugin on, so it answers with the space loaded — a script is told that key.
  """
  @spec pages_named_like(String.t(), pos_integer()) :: [Page.t()]
  def pages_named_like(term, limit \\ 10) do
    from(p in Page,
      join: s in assoc(p, :space),
      where: is_nil(p.deleted_at),
      preload: [space: s]
    )
    |> titled_like(term)
    |> order_by([p], asc: p.title)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Finds a page by space key and its Confluence id.

  `filter` narrows the query with the caller's readable-pages rule
  (`Authorization.readable_pages/1`) — the query carries the page binding as
  `:page`, which the rule refers to. Passed, a page the reader may not open is
  *not found*, which is the answer this app gives a page outside a reader's
  reach and a page that was never mirrored alike, so the permission question
  costs no second round trip. Omitted, the caller has already decided.
  """
  def find_page_by_path(space_key, confluence_id, filter \\ nil) do
    from(p in Page,
      as: :page,
      join: s in assoc(p, :space),
      where:
        s.key == ^String.upcase(space_key) and p.confluence_id == ^confluence_id and
          is_nil(p.deleted_at),
      preload: [space: s]
    )
    |> narrow_page_query(filter)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      page -> {:ok, page}
    end
  end

  defp narrow_page_query(query, nil), do: query
  defp narrow_page_query(query, filter), do: filter.(query)

  @doc """
  Finds a page by space key and exact title.

  Confluence keeps titles unique within a space, and a caller that has a title
  in hand (a person quoting a page, an assistant that saw it in a list) should
  not have to resolve an id first. The comparison is exact, like Confluence's
  own: a near miss is a different page.
  """
  def find_page_by_title(space_key, title) do
    from(p in Page,
      join: s in assoc(p, :space),
      where: s.key == ^String.upcase(space_key) and p.title == ^title and is_nil(p.deleted_at),
      preload: [space: s]
    )
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      page -> {:ok, page}
    end
  end

  @doc """
  The address of a page named by its space and title — what a link written that
  way needs, and nothing else.

  `find_page_by_title/2` answers with the page itself, both bodies included and
  its space preloaded, because a caller may want to render it. A body's titled
  links only need a URL, and one page can carry a dozen of them: this is that
  question, asked as one row of three columns.
  """
  @spec page_ref_by_title(String.t(), String.t()) :: map() | nil
  def page_ref_by_title(space_key, title) do
    from(p in Page,
      join: s in assoc(p, :space),
      where: s.key == ^String.upcase(space_key) and p.title == ^title and is_nil(p.deleted_at),
      limit: 1,
      select: %{space_key: s.key, confluence_id: p.confluence_id, slug: p.slug}
    )
    |> Repo.one()
  end

  @doc """
  Inserts a page, or updates the one the mirror already holds for its Confluence
  id.

  Options:

    * `:page` — the row this write is for, when the caller has just looked it up
      (see `page_to_write/2`), or `nil` when the caller knows the mirror has none
    * `:details_stale` — clear `details_synced_at` in the same statement, for a
      page whose version moved: its comments and files are stale by definition
  """
  def upsert_page(space, attrs, opts \\ []) do
    page = page_to_write(attrs, opts)

    page
    |> Page.changeset(Map.put(attrs, :space_id, space.id))
    # `cast/4` reads an empty string as an absent value, and a store may declare
    # `slug` NOT NULL (a SQLite one does), where an omitted slug is a refused
    # insert. A title with nothing ASCII in it has the empty segment, which is
    # what the URLs and `slug_match?/2` already read as "serve by id".
    |> Ecto.Changeset.put_change(:slug, slug_of(attrs))
    |> clear_details_if_stale(opts)
    |> revive_page()
    |> Repo.insert_or_update()
  end

  # `force_change/3`, not `put_change/3`: a row handed over by the sync carries
  # three fields, so its `details_synced_at` is nil in memory whether or not the
  # stored row has one, and `put_change` would drop a change that looks like no
  # change at all — leaving the old mark on a page whose version just moved.
  defp clear_details_if_stale(changeset, opts) do
    if Keyword.get(opts, :details_stale, false) do
      Ecto.Changeset.force_change(changeset, :details_synced_at, nil)
    else
      changeset
    end
  end

  # A caller that has just looked the row up hands it over (`page:`) — the sync
  # holds its whole chunk of rows, and asking again was a whole page row read per
  # changed page. `page: nil` is the caller saying the mirror has none, which is
  # what its own change decision already concluded. Only the three fields the
  # write reads are taken: its identity, and whether it was trashed (a page that
  # comes back is revived unless a person trashed it).
  defp page_to_write(attrs, opts) do
    case Keyword.fetch(opts, :page) do
      {:ok, nil} ->
        %Page{}

      {:ok, known} ->
        %Page{
          id: Map.fetch!(known, :db_id),
          deleted_at: Map.get(known, :deleted_at),
          deleted_reason: Map.get(known, :deleted_reason)
        }
        |> Ecto.put_meta(state: :loaded)

      :error ->
        Repo.get_by(Page, confluence_id: attrs.confluence_id) || %Page{}
    end
  end

  defp slug_of(attrs), do: Map.get(attrs, :slug) || Map.get(attrs, "slug") || ""

  @doc """
  Keeps a slide deck the mirror has read, as a page row of its own.

  A deck is content of the site like a page is: it has a title, a space, a
  version and a place in the tree, and a mirror that only links it leaves a
  reader to open a product they may have no licence for. What the row holds is
  the record — there is no slide document on any surface to hold as well — and
  the page view tells a reader exactly that.

  Idempotent by `confluence_id`, like every other content row, so a page read
  twice writes the deck twice and ends in the same state.
  """
  @spec upsert_slide(Space.t(), integer(), map(), String.t() | nil) ::
          {:ok, Page.t()} | {:error, Ecto.Changeset.t()}
  def upsert_slide(%Space{} = space, confluence_id, record, url \\ nil) do
    title = Map.get(record, "title") || "Slide deck #{confluence_id}"

    upsert_page(space, %{
      confluence_id: confluence_id,
      type: "slide",
      title: title,
      slug: Page.slugify(title),
      version_number: get_in(record, ["latestVersion", "number"]) || 1,
      external_url: url || get_in(record, ["links", "webUi"]),
      external_updated_at: version_time(record),
      # A deck's record carries no body — this is not "not read yet", it is all
      # there is — so the body stays empty on purpose and the view branches on
      # the type rather than on a missing body.
      body_storage: "",
      synced_at: now()
    })
  end

  # When the deck's version was made, as the site says it; a record without a
  # time leaves the page saying "never", which is worse than saying nothing, so
  # the row falls back to when this mirror read it.
  defp version_time(record) do
    with created when is_binary(created) <- get_in(record, ["latestVersion", "createdAt"]),
         {:ok, time, _offset} <- DateTime.from_iso8601(created) do
      DateTime.truncate(time, :second)
    else
      _unknown -> now()
    end
  end

  @doc "Stores the rendered HTML and the derived search text."
  @spec update_rendered(Page.t(), map()) :: {:ok, Page.t()} | {:error, Ecto.Changeset.t()}
  def update_rendered(page, attrs) do
    page
    |> Ecto.Changeset.change(attrs)
    |> Repo.update()
  end

  @doc """
  Writes a page's label set: the join rows, the label rows they name, and the
  denormalised array the queries narrow by.

  `:nothing_to_clear` is the caller saying the page has no join rows yet — it was
  inserted by this run, or the chunk's presence read found none — so the `DELETE`
  the writer opens with can go. On an initial import that was a statement per
  page spent removing nothing.
  """
  def replace_labels(page, label_names, opts \\ []) do
    names = prepare_labels(label_names)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.transaction(fn ->
      unless Keyword.get(opts, :nothing_to_clear, false) do
        from(pl in "page_labels", where: pl.page_id == ^page.id) |> Repo.delete_all()
      end

      # One statement per page, not three per label. A page of two labels was an
      # insert, a read for the id it might already have had, and a join row —
      # twice — and a snapshot writes hundreds of thousands of them: on a 40-page
      # run the labels alone were 211 statements (docs/performance.md).
      if names != [] do
        Repo.insert_all(
          Label,
          Enum.map(names, &%{name: &1, inserted_at: now, updated_at: now}),
          on_conflict: :nothing,
          conflict_target: :name
        )

        ids = Repo.all(from(l in Label, where: l.name in ^names, select: l.id))

        Repo.insert_all(
          "page_labels",
          Enum.map(ids, &%{page_id: page.id, label_id: &1}),
          on_conflict: :nothing,
          conflict_target: [:page_id, :label_id]
        )
      end

      # Set rather than changed: a caller holding a stale struct (the page as it
      # was before this write) would give `Changeset.change/2` nothing to do when
      # the new list matches what that struct still says — which is how an empty
      # list used to leave the old labels in the array.
      Repo.update_all(from(p in Page, where: p.id == ^page.id), set: [labels: names])

      %{page | labels: names}
    end)
  end

  @doc """
  The label names as the mirror spells them: trimmed, down-cased, blanks
  dropped, no repeats, one order.

  Confluence counts `Runbook` and `runbook` as one label, and the sync compares
  the list it just read with the one the row already carries to decide whether
  there is anything to write — so both sides of that comparison are this
  function's output rather than the site's spelling.
  """
  @spec prepare_labels([String.t()]) :: [String.t()]
  def prepare_labels(label_names) do
    label_names
    |> Enum.map(&Label.normalise/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Replaces the outgoing links of a page and resolves targets already in the
  mirror.

  `:index` is `page_index/0` as the caller already has it — the details pass holds
  one for the whole batch, and a sync that rebuilt the map per page read every
  page of the mirror once per changed page. Without it the map is read here.
  """
  def replace_links(page, links, opts \\ []) do
    index = Keyword.get(opts, :index) || page_index()

    rows =
      links
      |> Enum.uniq_by(&{&1.href, &1.kind})
      |> Enum.map(fn link ->
        target = index[link.target_confluence_id]

        %{
          source_page_id: page.id,
          target_page_id: target && target.db_id,
          target_confluence_id: link.target_confluence_id,
          href: link.href,
          kind: link.kind,
          label: link.label,
          inserted_at: now(),
          updated_at: now()
        }
      end)

    Repo.transaction(fn ->
      from(l in Link, where: l.source_page_id == ^page.id) |> Repo.delete_all()

      if rows != [] do
        Repo.insert_all(Link, rows)
      end

      :ok
    end)
  end

  @doc """
  Points every page at its parent's local id once all pages of a space exist.

  Confluence only gives us parent *Confluence ids*; the tree in Postgres uses
  local ids, so this runs after a snapshot upsert.
  """
  def resolve_parents(space) do
    pages =
      Repo.all(from p in Page, where: p.space_id == ^space.id and is_nil(p.deleted_at))

    by_confluence_id = Map.new(pages, &{&1.confluence_id, &1})

    Enum.each(pages, fn page ->
      parent = page.ancestors |> List.last() |> then(&by_confluence_id[&1])

      parent_id =
        case parent do
          nil -> nil
          %Page{id: id} -> id
        end

      if parent_id != page.parent_id do
        page |> Ecto.Changeset.change(parent_id: parent_id) |> Repo.update!()
      end
    end)

    :ok
  end

  @doc """
  Marks pages of `space` that Confluence no longer returns as deleted, and their
  comments with them.

  Rows are kept for the audit log and for an administrator to purge from the
  trash; queries filter on `deleted_at`.
  """
  def mark_missing_deleted(space, seen_confluence_ids) do
    now = now()

    ids =
      from(p in Page,
        where:
          p.space_id == ^space.id and is_nil(p.deleted_at) and
            p.confluence_id not in ^Enum.to_list(seen_confluence_ids),
        select: p.id
      )
      |> Repo.all()

    trash_pages(ids, now, "vanished")
    length(ids)
  end

  @doc """
  Records which of `space`'s pages the site's own listing did not name.

  A page the listing names is one the site still publishes, so whatever absence
  it carried is cleared. A page it does not name gets `absent_since` — the first
  time the mirror noticed, kept on later passes so the review screen can say how
  long something has been gone.

  Nothing is trashed here. A listing is evidence, and what a listing leaves out
  can also be a permission the token lost or a space it may no longer read, so
  an administrator decides (see `ConfluencePhxMirror.Trash`). Returns
  `{newly_absent, still_there}`.
  """
  @spec mark_absent(Space.t(), [integer()]) :: {non_neg_integer(), non_neg_integer()}
  def mark_absent(%Space{} = space, seen_confluence_ids) do
    now = now()
    seen = Enum.to_list(seen_confluence_ids)

    {cleared, _} =
      from(p in Page,
        where:
          p.space_id == ^space.id and not is_nil(p.absent_since) and
            p.confluence_id in ^seen
      )
      |> Repo.update_all(set: [absent_since: nil, updated_at: now])

    ids =
      from(p in Page,
        where:
          p.space_id == ^space.id and is_nil(p.deleted_at) and
            is_nil(p.absent_since) and p.confluence_id not in ^seen,
        select: p.id
      )
      |> Repo.all()

    {marked, _} =
      from(p in Page, where: p.id in ^ids)
      |> Repo.update_all(set: [absent_since: now, updated_at: now])

    {marked, cleared}
  end

  @doc """
  Live pages the site did not list, newest absence first.

  Options: `:space_id`, `:limit`, `:offset`, `:query` — which matches the page's
  title or the key of the space it belongs to.
  """
  def absent_pages(opts \\ []) do
    query =
      from(p in Page,
        join: s in assoc(p, :space),
        where: is_nil(p.deleted_at) and not is_nil(p.absent_since),
        order_by: [desc: p.absent_since, asc: p.title],
        select: {p, s}
      )

    case Keyword.get(opts, :space_id) do
      nil -> query
      space_id -> where(query, [p, _s], p.space_id == ^space_id)
    end
    |> titled_like(Keyword.get(opts, :query, ""))
    |> paged(Keyword.get(opts, :limit), Keyword.get(opts, :offset, 0))
    |> Repo.all()
  end

  @doc "How many live pages the site did not list, under the same filter the list shows."
  def count_absent_pages(opts \\ []) do
    query =
      from(p in Page,
        join: s in assoc(p, :space),
        where: is_nil(p.deleted_at) and not is_nil(p.absent_since),
        select: count(p.id)
      )

    query =
      case Keyword.get(opts, :space_id) do
        nil -> query
        space_id -> where(query, [p, _s], p.space_id == ^space_id)
      end

    query
    |> titled_like(Keyword.get(opts, :query, ""))
    |> Repo.one()
  end

  @doc """
  How many live spaces the mirror holds — what a check has to get through.

  Counted over the spaces this mirror is configured to keep, like every listing:
  a row waiting for the run that trashes it is not a space the mirror holds.
  """
  def count_spaces do
    from(s in Space, where: is_nil(s.deleted_at))
    |> SpaceScope.in_scope()
    |> Repo.aggregate(:count)
  end

  @doc """
  How many absent pages each space holds, most first.

  The review screen starts here: an operator sees which spaces disagree with the
  site before reading a single page title.
  """
  def absent_spaces do
    from(p in Page,
      join: s in assoc(p, :space),
      where: is_nil(p.deleted_at) and not is_nil(p.absent_since),
      group_by: [s.id, s.key, s.name],
      order_by: [desc: count(p.id)],
      select: %{space: s, pages: count(p.id), since: min(p.absent_since)}
    )
    |> Repo.all()
  end

  @doc "How many live pages the site did not list."
  def count_absent do
    Repo.one(
      from p in Page,
        where: is_nil(p.deleted_at) and not is_nil(p.absent_since),
        select: count(p.id)
    )
  end

  @doc "How many live pages of `space` the site did not list."
  def count_absent(space_id) do
    Repo.one(
      from p in Page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at) and not is_nil(p.absent_since),
        select: count(p.id)
    )
  end

  @doc """
  Moves every absent page of `space` to the trash, saying why they left.

  One statement for the pages and one for their comments, both driven by a
  subquery — the ids never travel through Elixir. That is what makes a space with
  tens of thousands of absent pages safe to clear: reading them first would hold
  the whole list in memory and then send it back as one `IN` clause, which is
  both slow and, past Postgres' parameter limit, a job that cannot run at all.

  The mirror keeps the rows (and their comments) for the audit trail; an
  administrator purges them from `/admin/trash` when the decision is final.
  Returns how many pages moved.
  """
  @spec trash_absent_pages(Space.t()) :: non_neg_integer()
  def trash_absent_pages(%Space{} = space) do
    trash_absent(
      from(p in Page,
        where: p.space_id == ^space.id and is_nil(p.deleted_at) and not is_nil(p.absent_since),
        select: p.id
      )
    )
  end

  @doc """
  Moves every absent page in the mirror to the trash, whatever space it is in.

  The same work as `trash_absent_pages/1` without the space: a site with a
  hundred spaces the site no longer lists would otherwise be a hundred clicks, and
  a check over a hundred thousand pages finds its absentees in whatever order it
  met them. One transaction, no ids in Elixir, one number back.
  """
  @spec trash_all_absent() :: non_neg_integer()
  def trash_all_absent do
    trash_absent(
      from(p in Page, where: is_nil(p.deleted_at) and not is_nil(p.absent_since), select: p.id)
    )
  end

  # Everything that hangs off the pages goes first, while `absent_since` is still
  # what selects them; the update below clears it.
  defp trash_absent(absent) do
    {:ok, trashed} =
      Repo.transaction(fn ->
        now = now()

        from(r in PageRestriction, where: r.page_id in subquery(absent))
        |> mirror_rows()
        |> Repo.delete_all()

        from(c in Comment, where: c.page_id in subquery(absent) and is_nil(c.deleted_at))
        |> Repo.update_all(set: [deleted_at: now, updated_at: now])

        {trashed, _} =
          from(p in Page, where: p.id in subquery(absent))
          |> Repo.update_all(
            set: [deleted_at: now, deleted_reason: "vanished", absent_since: nil, updated_at: now]
          )

        trashed
      end)

    trashed
  end

  @doc """
  Marks one page deleted, keeping it for the audit trail and the trash.

  `reason` is `"manual"` when an administrator chose the page and `"vanished"`
  when a listing left it out.

  Asking twice means the same thing, so a repeated request leaves the row alone:
  `deleted_at` is the retention clock, and a delivery that arrives again must not
  extend how long the page is kept. The reason is monotonic — a decision outranks
  an inference — because a sync lifts a `"vanished"` page the moment the site
  lists it again, and it must not lift one somebody chose to remove.
  """
  def mark_deleted(confluence_id, reason \\ "manual") do
    case Repo.get_by(Page, confluence_id: confluence_id) do
      nil -> {:error, :not_found}
      page -> trash_row(page, reason)
    end
  end

  defp trash_row(%Page{deleted_reason: "manual"} = page, _inference), do: {:ok, page}

  defp trash_row(%Page{deleted_at: at, deleted_reason: reason} = page, reason)
       when not is_nil(at),
       do: {:ok, page}

  # A trashed page is not also waiting for a listing that names it: the two are
  # different answers to "why is this page not served", and carrying the absence
  # across a trash makes the next run re-read a page it was told to leave alone.
  defp trash_row(page, reason) do
    now = now()

    page =
      page
      |> Ecto.Changeset.change(deleted_at: now, deleted_reason: reason, absent_since: nil)
      |> Repo.update!()

    trash_comments([page.id], now)
    discard_page_overlays([page.id])
    {:ok, page}
  end

  # ---------------------------------------------------------------------------
  # Trash
  # ---------------------------------------------------------------------------

  @doc """
  Live spaces the site's own listing did not name — answered, never acted on.

  A space missing from a listing is as likely to be a token that lost access to
  it as a space somebody deleted: Confluence hides an unreadable space from the
  listing exactly as it hides a deleted one. So `Sync` reports these and an
  operator decides; nothing is trashed on the strength of an answer that cannot
  tell the two apart.
  """
  @spec spaces_not_listed([String.t()]) :: [Space.t()]
  def spaces_not_listed(seen_keys) do
    keep = Enum.map(seen_keys, &Space.normalise_key/1)

    from(s in Space,
      where: is_nil(s.deleted_at) and s.key not in ^keep,
      order_by: s.key
    )
    |> Repo.all()
  end

  @doc """
  Trashes the mirrored spaces a listing no longer names, with their pages and
  those pages' comments. Returns `{spaces, pages}`.

  The same rule as a deleted page: the space stops being readable here, but its
  rows stay until an administrator purges them (`ConfluencePhxMirror.Trash`).

  This is the operator's hand, not the sync's: a listing cannot tell a deletion
  from an access the token lost, so `Sync` reports an unlisted space and leaves
  it alone (`spaces_not_listed/1`). Whoever knows the space really is gone calls
  this — from `/admin/spaces` when a key is removed there.
  """
  def prune_missing_spaces(seen_keys) do
    keep = Enum.map(seen_keys, &Space.normalise_key/1)

    from(s in Space, where: is_nil(s.deleted_at) and s.key not in ^keep)
    |> Repo.all()
    |> Enum.map(&{&1, trash_space(&1)})
  end

  @doc """
  Trashes one space with its pages and their comments; returns how many pages.

  `reason` says who decided, and it matters later: `"vanished"` is a listing that
  stopped naming the space, `"manual"` is an operator's decision and survives the
  next sync (`lift_vanishing/1`).
  """
  def trash_space(%Space{} = space, reason \\ "vanished") do
    now = now()

    ids =
      from(p in Page, where: p.space_id == ^space.id and is_nil(p.deleted_at), select: p.id)
      |> Repo.all()

    trash_pages(ids, now, reason)
    discard_space_overlay(space.id)

    from(s in Space, where: s.id == ^space.id and is_nil(s.deleted_at))
    |> Repo.update_all(set: [deleted_at: now, updated_at: now])

    length(ids)
  end

  @doc """
  Spaces in the trash, newest first, with the number of pages that go with each.

  Option `:older_than` keeps only what was trashed at or before that moment —
  the question a retention policy asks (see `ConfluencePhxMirror.Trash`).
  """
  def trashed_spaces(opts \\ []) do
    query =
      from(s in Space,
        where: not is_nil(s.deleted_at),
        order_by: [desc: s.deleted_at],
        select: {s, fragment("(SELECT count(*) FROM pages p WHERE p.space_id = ?)", s.id)}
      )

    case Keyword.get(opts, :older_than) do
      nil -> query
      cutoff -> where(query, [s, _pages], s.deleted_at <= ^cutoff)
    end
    |> Repo.all()
  end

  @doc """
  Trashed pages and blog posts that did not go with a trashed space.

  Options: `:type` (`"page"` or `"blogpost"`), `:limit`, `:offset`, `:query` —
  which matches the page's title or the key of the space it belongs to — and
  `:older_than`, which keeps only what was trashed at or before that moment, the
  question a retention policy asks.
  """
  def trashed_pages(opts \\ []) do
    query =
      from(p in Page,
        join: s in assoc(p, :space),
        where: not is_nil(p.deleted_at) and is_nil(s.deleted_at),
        order_by: [desc: p.deleted_at, asc: p.title],
        select: {p, s}
      )
      |> maybe_page(opts)

    query =
      case Keyword.get(opts, :type) do
        nil -> query
        type -> where(query, [p, _s], p.type == ^type)
      end

    query =
      case Keyword.get(opts, :older_than) do
        nil -> query
        cutoff -> where(query, [p, _s], p.deleted_at <= ^cutoff)
      end

    query
    |> titled_like(Keyword.get(opts, :query, ""))
    |> Repo.all()
  end

  @doc "How many trashed pages the list is paging through, under the same filter."
  def count_trashed_pages(opts \\ []) do
    from(p in Page,
      join: s in assoc(p, :space),
      where: not is_nil(p.deleted_at) and is_nil(s.deleted_at),
      select: count(p.id)
    )
    |> titled_like(Keyword.get(opts, :query, ""))
    |> Repo.one()
  end

  @doc """
  Removes a trashed space for good: its pages, their comments and attachments,
  and every row that hangs off them (Postgres cascades), plus its icon.

  Returns the blob keys the caller must delete from the store. Refuses a space
  that is not in the trash, so a live space cannot be purged by mistake.
  """
  def purge_space(%Space{} = space) do
    case Repo.get(Space, space.id) do
      %Space{deleted_at: %DateTime{}} = trashed ->
        Repo.transaction(fn ->
          keys =
            from(a in Attachment,
              join: p in assoc(a, :page),
              where: p.space_id == ^trashed.id,
              select: a.blob_key
            )
            |> blob_keys()

          pages = Repo.aggregate(from(p in Page, where: p.space_id == ^trashed.id), :count)
          Repo.delete!(trashed)

          %{
            pages: pages,
            blob_keys: [trashed.icon_blob_key | keys] |> Enum.reject(&is_nil/1) |> Enum.uniq()
          }
        end)

      nil ->
        {:error, :not_found}

      _live ->
        {:error, :not_trashed}
    end
  end

  @doc """
  Removes a trashed page for good, with its comments, attachments and the rows
  that hang off it. Returns the blob keys the caller must delete.
  """
  def purge_page(%Page{} = page) do
    case Repo.get(Page, page.id) do
      %Page{deleted_at: %DateTime{}} = trashed ->
        Repo.transaction(fn ->
          keys =
            from(a in Attachment, where: a.page_id == ^trashed.id, select: a.blob_key)
            |> blob_keys()

          Repo.delete!(trashed)
          %{blob_keys: keys}
        end)

      nil ->
        {:error, :not_found}

      _live ->
        {:error, :not_trashed}
    end
  end

  defp blob_keys(query), do: query |> Repo.all() |> Enum.reject(&is_nil/1)

  # The counterpart of trashing: something that disappeared and came back — a
  # page restored from Confluence's trash, a space someone deleted by mistake —
  # is live again the moment a sync sees it. Nothing revives on its own.
  #
  # Two halves to that, because the trash holds two different things:
  #
  #   * "vanished" is the mirror's own inference, drawn from a listing that left
  #     the page out. A page the site has just handed us disproves it, so it is
  #     lifted;
  #   * "manual" is an administrator's decision, and stays (`lift_vanishing/1`).
  #
  # A page we have just read is also not *absent*: an absence is a verdict from a
  # listing that is older than this write, and carrying it further would keep a
  # page we hold in the review list of pages the site no longer names. A space has
  # only the first of those two states, so it is cleared by its own helper.
  defp revive_page(changeset) do
    changeset
    |> Ecto.Changeset.put_change(:absent_since, nil)
    |> lift_vanishing()
  end

  # A page an administrator trashed (`mark_deleted/2`) stays trashed: a sync does
  # not get to undo a person's decision, and the page waits for a purge.
  defp lift_vanishing(%{data: %{deleted_reason: "manual"}} = changeset), do: changeset

  defp lift_vanishing(changeset) do
    changeset
    |> Ecto.Changeset.put_change(:deleted_at, nil)
    |> Ecto.Changeset.put_change(:deleted_reason, nil)
  end

  defp revive_space(changeset), do: Ecto.Changeset.put_change(changeset, :deleted_at, nil)

  defp trash_pages([], _now, _reason), do: 0

  defp trash_pages(ids, now, reason) do
    {pages, _} =
      from(p in Page, where: p.id in ^ids)
      |> Repo.update_all(
        set: [deleted_at: now, deleted_reason: reason, absent_since: nil, updated_at: now]
      )

    trash_comments(ids, now)
    discard_page_overlays(ids)
    pages
  end

  # A page that leaves the mirror takes the mirror's own access decisions with
  # it. A grant or a removal is about a page somebody could open, and a trashed
  # page is not one; keeping them would also mean a page that comes back carried
  # a decision nobody re-made. The site's rows stay for the audit trail — a
  # revived page is re-read from the source anyway.
  defp discard_page_overlays(page_ids) do
    from(r in PageRestriction, where: r.page_id in ^page_ids)
    |> mirror_rows()
    |> Repo.delete_all()
  end

  # The rows this mirror wrote rather than the site: a grant or a removal.
  defp mirror_rows(queryable) do
    from(r in queryable, where: not is_nil(r.granted_by_id) or not is_nil(r.revoked_by_id))
  end

  defp discard_space_overlay(space_id) do
    from(c in SpacePermission,
      where:
        c.space_id == ^space_id and
          (not is_nil(c.granted_by_id) or not is_nil(c.revoked_by_id))
    )
    |> Repo.delete_all()
  end

  defp trash_comments(page_ids, now) do
    {comments, _} =
      from(c in Comment, where: c.page_id in ^page_ids and is_nil(c.deleted_at))
      |> Repo.update_all(set: [deleted_at: now, updated_at: now])

    comments
  end

  @doc """
  Map of `confluence_id => %{space_key, confluence_id, slug}` used by the
  renderer to resolve cross-links without N queries.
  """
  def page_index do
    from(p in Page,
      join: s in assoc(p, :space),
      where: is_nil(p.deleted_at),
      select: {p.confluence_id, p.id, s.key, p.slug}
    )
    |> Repo.all()
    |> Map.new(fn {confluence_id, db_id, space_key, slug} ->
      {confluence_id,
       %{db_id: db_id, space_key: space_key, confluence_id: confluence_id, slug: slug}}
    end)
  end

  # ---------------------------------------------------------------------------
  # Trees, navigation and backlinks
  # ---------------------------------------------------------------------------

  @doc """
  Root pages of a space, as the space overview draws them.

  No space preload and no bodies: the overview already holds the space, and a
  card needs a title, a link and an excerpt.

  Options: `:limit`. The overview shows a handful and links to the catalog; a
  space with three hundred root pages is not worth three hundred cards.
  """
  def root_pages(space_id, opts \\ []) do
    from(p in Page,
      as: :page,
      where: p.space_id == ^space_id and is_nil(p.parent_id) and is_nil(p.deleted_at),
      order_by: [asc: p.title],
      select: %{
        id: p.id,
        space_id: p.space_id,
        confluence_id: p.confluence_id,
        type: p.type,
        title: p.title,
        slug: p.slug,
        body_text: p.body_text,
        external_updated_at: p.external_updated_at
      }
    )
    |> limit_rows(Keyword.get(opts, :limit))
    |> filtered(opts)
    |> Repo.all()
  end

  @doc """
  A space's top page — the one Confluence's macros call `@home`.

  The space row holds the site's own choice of homepage, which is the page a
  content tree starts from. A mirror that was never told one falls back to the
  space's first root page, which is where a tree would grow from anyway; a space
  with neither is `nil`, and the caller says so rather than drawing nothing.
  """
  @spec space_home(integer()) :: Page.t() | nil
  def space_home(space_id) do
    with %Space{homepage_confluence_id: id} when not is_nil(id) <- Repo.get(Space, space_id),
         {:ok, page} <- find_page(id) do
      page
    else
      _no_homepage -> first_root_page(space_id)
    end
  end

  defp first_root_page(space_id) do
    from(p in Page,
      where: p.space_id == ^space_id and is_nil(p.parent_id) and is_nil(p.deleted_at),
      order_by: [asc: p.title],
      limit: 1
    )
    |> Repo.one()
  end

  @doc "The pages directly below `page`, by title; `:limit` takes a window."
  def children(page, opts \\ []) do
    from(p in Page,
      as: :page,
      where: p.parent_id == ^page.id and is_nil(p.deleted_at),
      order_by: [asc: p.title],
      preload: [:space]
    )
    |> filtered(opts)
    |> paged(Keyword.get(opts, :limit), Keyword.get(opts, :offset, 0))
    |> Repo.all()
  end

  @doc """
  Every page below `page`, transitively, one level at a time.

  `ancestors` is the trail the sync denormalises onto each page, so a descendant
  is a row that names the page in that array: one statement backed by the GIN
  index answers a subtree of any size, however deep. A branch can be hundreds of
  pages, so the window (`:start`, `:limit`) and the total are read the way every
  other catalogue reads them, instead of loading the subtree to count it.

  Options: `:start` — rows to skip (default 0); `:limit`; `:filter` — an
  authorization narrowing over the `:page` binding.

  Returns `%{items: [%Page{}], total: count}` in level order — every page before
  the pages below it, siblings by title — with each row's `ancestors` intact, so
  a caller can say how far below `page` it sits (`Mirror.Page.depth_below/2`).
  """
  def descendants(%Page{confluence_id: id}, opts \\ []) do
    query =
      from(p in Page,
        as: :page,
        where: is_nil(p.deleted_at)
      )
      |> naming_ancestor(id)
      |> filtered(opts)

    %{
      items:
        query
        |> ancestor_depth()
        |> order_by([p], asc: p.title, asc: p.confluence_id)
        |> paged(
          Keyword.get(opts, :limit),
          max(Keyword.get(opts, :start, 0), 0)
        )
        |> preload(:space)
        |> Repo.all(),
      total: query |> select([p], count(p.id)) |> Repo.one()
    }
  end

  # `ancestors` is the trail denormalised onto each page: an `integer[]` on the
  # deployment, JSON in the tool's SQLite. `ANY` and `cardinality` are the first
  # engine's spelling of "names this page" and "how deep"; `json_each` and
  # `json_array_length` are the second's, and `Search.Lite` already writes them
  # for the same column.
  defp naming_ancestor(query, id) do
    if ConfluencePhxMirror.Migration.postgres?() do
      where(query, [p], fragment("? = ANY(?)", ^id, p.ancestors))
    else
      where(
        query,
        [p],
        fragment("EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?)", p.ancestors, ^id)
      )
    end
  end

  defp ancestor_depth(query) do
    if ConfluencePhxMirror.Migration.postgres?() do
      order_by(query, [p], asc: fragment("cardinality(?)", p.ancestors))
    else
      order_by(query, [p], asc: fragment("json_array_length(?)", p.ancestors))
    end
  end

  @doc """
  Every page of a space as the fields a page tree needs.

  The sidebar learned this the expensive way: a tree needs ids, titles and
  parents, not bodies, and selecting whole rows made one space map cost as much
  as its content. This is the same six columns for a caller that wants the whole
  space at once (the MCP server's `confluence_get_space_page_tree`).

  Options: `:limit` (rows, plus one read to say whether the tree was cut) and
  `:filter` (an authorization narrowing over the `:page` binding).

  Returns `%{rows: [row], truncated?: boolean}` in sibling order.
  """
  def space_tree(space_id, opts \\ []) do
    limit = Keyword.get(opts, :limit)

    rows =
      from(p in Page,
        as: :page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        order_by: [asc: p.title],
        select: %{
          id: p.id,
          confluence_id: p.confluence_id,
          parent_id: p.parent_id,
          type: p.type,
          title: p.title,
          slug: p.slug,
          ancestors: p.ancestors,
          external_updated_at: p.external_updated_at
        }
      )
      |> limit_rows(limit && limit + 1)
      |> filtered(opts)
      |> Repo.all()

    if limit && length(rows) > limit do
      %{rows: Enum.take(rows, limit), truncated?: true}
    else
      %{rows: rows, truncated?: false}
    end
  end

  @doc """
  Who is named on each page of a space, one light row per page.

  A contributor list is names and counts, not content: the body stays in the
  database and one row per page is all the counting needs. The rows carry the
  space they are in as well as the page id, because the caller that narrows them
  (`Authorization.readable_alongside/2`) decides both from those two numbers.

  Options: `:limit` — rows to read, so a caller can ask for one more than its cap
  and learn whether the space was larger than it meant to scan.
  """
  def space_authors(space_id, opts \\ []) do
    from(p in Page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at) and not is_nil(p.author_name),
      select: %{
        id: p.id,
        space_id: p.space_id,
        name: p.author_name,
        account_id: p.author_account_id
      }
    )
    |> limit_rows(Keyword.get(opts, :limit))
    |> Repo.all()
  end

  @doc """
  The pages of a space whose stored body carries `marker`, with the body itself.

  Tasks and decisions live inside page bodies rather than in a table of their
  own, so a report over them reads the bodies that have any. `marker` is the
  literal class name Confluence gives the list (`inline-task-list`,
  `decision-list`), which keeps the scan to the pages that could answer; the
  caller caps how many bodies it will take and reads the body of each.

  Options: `:limit` — pages to read, newest first.
  """
  def item_pages(space_id, marker, opts \\ []) do
    from(p in Page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at),
      where: like(p.body_export, ^"%#{marker}%"),
      order_by: [desc: p.external_updated_at],
      select: %{
        id: p.id,
        space_id: p.space_id,
        title: p.title,
        slug: p.slug,
        type: p.type,
        confluence_id: p.confluence_id,
        body_export: p.body_export
      }
    )
    |> limit_rows(Keyword.get(opts, :limit))
    |> Repo.all()
  end

  @doc """
  How many children a page has.

  A front page with five hundred children is normal in a big space, and a page
  that lists all of them is a page nobody scrolls. The count lets the page show
  a window and say how much is behind it.
  """
  def count_children(%Page{} = page, opts \\ []) do
    from(p in Page, as: :page, where: p.parent_id == ^page.id and is_nil(p.deleted_at))
    |> filtered(opts)
    |> Repo.aggregate(:count)
  end

  @doc """
  Everything a page view draws around one page: its ancestors, its children and
  how many there are, its files, its comments, the pages that link here, the
  links it makes, and the sidebar branch.

  One page view asks for all of it, so it is read in one call and kept until the
  content moves, the way the totals are kept. The rows are small (titles and
  slugs, not bodies), and the version that decides whether they are still good is
  the one the totals use: a write to any page, a space, or a permission drops
  them.

  `:viewer` is what keeps one reader's answer from being another's: a bundle
  narrowed by `:filter` describes the pages *that* reader may open, and is filed
  under the key the caller gives for them (`Authorization.viewer_key/1` — their
  identities and groups, which are what the rule asks about). A caller that
  narrows nothing passes `:everyone`, and every reader shares the bundle.

  The page is the one a page view already has: read with its space
  (`find_page_by_path/2` does that), because a crumb names the space and a second
  read of it would be the round trip this exists to save.
  """
  @spec page_view_bundle(Page.t(), keyword()) :: map()
  def page_view_bundle(%Page{} = page, opts \\ []) do
    kind = Keyword.get(opts, :kind, :page)
    filter = Keyword.get(opts, :filter)
    viewer = Keyword.get(opts, :viewer, :everyone)

    Counters.fetch({:page_view, page.id, kind, viewer}, fn ->
      read_page_view(page, kind, filter, opts)
    end)
  end

  @page_view_children 10

  defp read_page_view(page, kind, filter, opts) do
    narrowed = if filter, do: [filter: filter], else: []

    %{
      breadcrumbs: if(kind == :page, do: breadcrumbs(page, narrowed), else: []),
      children:
        children(page, narrowed ++ [limit: Keyword.get(opts, :children, @page_view_children)]),
      child_count: count_children(page, narrowed),
      attachments: attachments(page),
      comments: comments(page),
      backlinks: backlinks(page, narrowed),
      outgoing_links: outgoing_links(page, narrowed),
      tree: branch_tree(page.space_id, branch_page(page, kind), narrowed)
    }
  end

  # A blog post is not part of the space's tree, so its view gets the space's
  # roots instead of the trail it is not on.
  defp branch_page(_page, :blog), do: nil
  defp branch_page(page, _kind), do: page

  @doc """
  The part of a space's tree the sidebar draws around `page`.

  A page view used to load every page of its space to draw the sidebar: at a
  thousand pages that is a thousand links and half a megabyte of response that
  no reader asked for, and it grows with the space, not with the page. What a
  reader navigates with is the trail from the root to the current page, so that
  is what is read: every level of the trail with its siblings, and the current
  page's children, `:siblings` rows per level (fifteen by default) around the
  reader's position.

  `truncated?` says a level was cut short, so the sidebar can offer the space's
  catalog — where the whole space can be searched and paged — instead of
  pretending the list is complete.

  Without a page it returns the space's root pages, which is what the overview
  and the catalogs need to know about the reader's position (nothing).

  Sibling order is alphabetical, and Confluence's rule that blog posts stay out
  of the page tree and archived pages stay out of navigation is kept: both are
  reachable through their catalogs. One statement, whatever the size.

  Options:

    * `:siblings` — rows per level (default 15)
    * `:filter` — a function applied to the query before it runs, which is how
      `Authorization.branch/3` keeps pages the reader may not open out of the
      sidebar without a second statement
  """
  def branch_tree(space_id, page \\ nil, opts \\ [])

  def branch_tree(space_id, nil, opts) do
    {nodes, truncated?} =
      space_id
      |> roots_query()
      |> filtered(opts)
      |> all_nodes()
      |> expand([], [], sibling_window(opts))

    %{nodes: nodes, truncated?: truncated?}
  end

  def branch_tree(space_id, %Page{} = page, opts) do
    path = (page.ancestors || []) ++ [page.confluence_id]
    nodes = space_id |> level_rows(page) |> filtered(opts) |> all_nodes()
    by_parent = Enum.group_by(nodes, & &1.parent_id)

    {tree, truncated?} = expand(by_parent[nil] || [], by_parent, path, sibling_window(opts))

    %{nodes: tree, truncated?: truncated?}
  end

  defp filtered(query, opts), do: Keyword.get(opts, :filter, & &1).(query)

  defp sibling_window(opts), do: Keyword.get(opts, :siblings, 15)

  # Rows whose parent is the root, the parent of an ancestor, or the page
  # itself: exactly the levels of the trail, plus the page's own children.
  defp level_rows(space_id, page) do
    ancestor_ids = page.ancestors || []
    parents = from(a in Page, where: a.confluence_id in ^ancestor_ids, select: a.id)

    navigation_query(space_id)
    |> where(
      [p],
      is_nil(p.parent_id) or p.id == ^page.id or p.parent_id == ^page.id or
        p.parent_id in subquery(parents)
    )
  end

  defp roots_query(space_id) do
    navigation_query(space_id) |> where([p], is_nil(p.parent_id))
  end

  @doc """
  The rows one sidebar node expands to, in the same shape the tree draws.

  The sidebar ships only the trail to the page being read; expanding a node asks
  for that node's children, so a space with a thousand pages costs one request
  per branch a reader actually opens.
  """
  def tree_children(space_id, %Page{} = page, opts \\ []) do
    space_id
    |> navigation_query()
    |> where([p], p.parent_id == ^page.id)
    |> filtered(opts)
    |> all_nodes()
  end

  # Only what the sidebar draws: selecting whole rows pulled `body_storage` and
  # `body_export` — every page's full content — to render titles and links.
  # Aliased `:page` so `Authorization.restrict_pages/2` can narrow it in place.
  defp navigation_query(space_id) do
    child = from(c in Page, where: c.parent_id == parent_as(:page).id and is_nil(c.deleted_at))

    from(p in Page,
      as: :page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at),
      where: p.status != "archived" and p.type != "blogpost",
      order_by: [asc: p.title],
      select: %{
        id: p.id,
        space_id: p.space_id,
        parent_id: p.parent_id,
        title: p.title,
        type: p.type,
        slug: p.slug,
        confluence_id: p.confluence_id,
        # Whether the sidebar draws a chevron: a node with nothing below it
        # should not offer to open. `all_nodes/1` turns the answer into a
        # boolean: Postgres says `true`, SQLite says 1.
        has_children: exists(child)
      }
    )
  end

  defp all_nodes(query) do
    query
    |> Repo.all()
    |> Enum.map(&%{&1 | has_children: to_boolean(&1.has_children)})
  end

  # `EXISTS` leaves Postgres as a boolean and SQLite as a 0/1 integer; the
  # chevron, and the JSON the sidebar is drawn from, should not have to know.
  defp to_boolean(value) when value in [true, 1], do: true
  defp to_boolean(value) when value in [false, 0], do: false

  # `path` is the trail below this level; the level is centred on the node that
  # leads to the current page, and only that node has children to expand.
  defp expand(nodes, by_parent, path, limit) do
    {shown, cut?} = window(nodes, limit, Enum.find(nodes, &(&1.confluence_id in path)))

    {built, deeper?} =
      Enum.map_reduce(shown, false, fn node, deeper? ->
        {children, child_cut?} =
          if node.confluence_id in path do
            expand(by_parent[node.id] || [], by_parent, path, limit)
          else
            {[], false}
          end

        {%{page: node, children: children}, deeper? or child_cut?}
      end)

    {built, cut? or deeper?}
  end

  defp window(nodes, limit, on_path) do
    count = length(nodes)

    if count <= limit do
      {nodes, false}
    else
      target = on_path && on_path.id
      index = Enum.find_index(nodes, &(&1.id == target)) || 0
      start = (index - div(limit, 2)) |> max(0) |> min(count - limit)
      {Enum.slice(nodes, start, limit), true}
    end
  end

  @doc "Breadcrumb trail (space included) in Confluence order."
  def breadcrumbs(%Page{} = page, opts \\ []) do
    [
      %{
        title: page.space.name,
        space_key: page.space.key,
        homepage_confluence_id: page.space.homepage_confluence_id,
        kind: :space
      }
    ] ++ Enum.map(ancestor_crumbs(page.ancestors, opts), &Map.put(&1, :kind, :page))
  end

  # A crumb needs a title and a link to a page, not a page: three columns and no
  # space preload keep the trail to one statement instead of two.
  defp ancestor_crumbs(ids, opts) when is_list(ids) do
    pages =
      from(p in Page,
        as: :page,
        where: p.confluence_id in ^ids and is_nil(p.deleted_at),
        select: %{title: p.title, confluence_id: p.confluence_id, slug: p.slug}
      )
      |> filtered(opts)
      |> Repo.all()

    by_id = Map.new(pages, &{&1.confluence_id, &1})
    Enum.flat_map(ids, &List.wrap(by_id[&1]))
  end

  @doc "Ancestor pages in Confluence order (root first)."
  def ancestor_pages(page, opts \\ [])

  def ancestor_pages(%Page{ancestors: ids}, opts) when is_list(ids) do
    pages =
      from(p in Page,
        as: :page,
        where: p.confluence_id in ^ids and is_nil(p.deleted_at),
        preload: [:space]
      )
      |> filtered(opts)
      |> Repo.all()

    by_id = Map.new(pages, &{&1.confluence_id, &1})
    Enum.flat_map(ids, fn id -> List.wrap(by_id[id]) end)
  end

  def ancestor_pages(_page, _opts), do: []

  @doc """
  Spaces by when the sync last read them, newest first, with live page counts.

  Both questions this asks about `pages` are asked of one space at a time — is
  there a live page in it, and how many — so `pages_live_by_space_index` answers
  them and the cost follows the window of spaces on screen rather than the
  mirror. Summing the whole table to count twenty rows cost 80 ms a draw on a
  130 057-page development mirror, twice per visit.

  A space the mirror holds no page for yet is listed too — a run has not reached
  it. One whose every page is in the trash is not, which is the rule the join
  this replaced enforced by accident: `is_nil(p.deleted_at)` keeps a space whose
  pages are missing, and drops one whose pages are all deleted.
  """
  def spaces_by_last_sync(limit, opts \\ []) do
    from(s in Space,
      as: :space,
      where: is_nil(s.deleted_at),
      where: exists(live_pages_of_space()) or not exists(pages_of_space()),
      where: ^last_sync_key(Keyword.get(opts, :key)),
      order_by: [desc_nulls_last: s.synced_at, asc: s.name],
      limit: ^limit,
      offset: ^Keyword.get(opts, :offset, 0),
      select:
        {s.key, s.name, s.synced_at,
         fragment(
           "(SELECT count(*) FROM pages WHERE pages.space_id = ? AND pages.deleted_at IS NULL)",
           s.id
         )}
    )
    |> SpaceScope.in_scope()
    |> named_like(Keyword.get(opts, :query, ""))
    |> Repo.all()
  end

  @doc """
  How many spaces hold at least one live page — what the mirrored list pages
  through, under the same filter it shows.

  One existence probe per space instead of a join over every page: counting the
  distinct spaces of that join read 130 057 rows to answer 151, 150 ms on the
  development mirror, where the probes take 1.9 ms.
  """
  def count_mirrored_spaces(opts \\ []) do
    from(s in Space,
      as: :space,
      where: is_nil(s.deleted_at),
      where: exists(live_pages_of_space()),
      select: count(s.id)
    )
    |> SpaceScope.in_scope()
    |> named_like(Keyword.get(opts, :query, ""))
    |> Repo.one()
  end

  # The two page questions the mirrored list asks of the space it is drawing,
  # written once so the list and its count cannot disagree about the filter.
  defp live_pages_of_space do
    from(p in Page, where: p.space_id == parent_as(:space).id and is_nil(p.deleted_at))
  end

  defp pages_of_space do
    from(p in Page, where: p.space_id == parent_as(:space).id)
  end

  @doc """
  Every live space, by key — what a run compares the site's own listing against.

  The whole struct comes back because a run needs three things from it at once:
  whether the space exists here at all, when its pages were last listed (`nil`
  means never, which is the case a run must repair), and whether it is personal.
  """
  @spec space_listing_state() :: %{String.t() => Space.t()}
  def space_listing_state do
    from(s in Space, where: is_nil(s.deleted_at))
    |> Repo.all()
    |> Map.new(&{&1.key, &1})
  end

  @doc """
  Records that `space`'s page listing has now been read.

  Written after the listing completes, never before: a run killed in the middle
  of a space leaves that space unlisted, and the next run reads it again instead
  of believing half of it.
  """
  @spec mark_space_listed(Space.t()) :: :ok
  def mark_space_listed(%Space{id: id}) do
    from(s in Space, where: s.id == ^id)
    |> Repo.update_all(set: [pages_listed_at: DateTime.utc_now() |> DateTime.truncate(:second)])

    :ok
  end

  defp last_sync_key(nil), do: dynamic(true)
  defp last_sync_key(key), do: dynamic([s], s.key == ^String.upcase(key))

  def get_space_home(space, opts \\ [])
  def get_space_home(%Space{homepage_confluence_id: nil}, _opts), do: nil

  def get_space_home(%Space{homepage_confluence_id: id}, opts) do
    # The overview and the redirect both know the space: the card needs a title,
    # a link and an excerpt, so the row is read without its body or its space.
    from(p in Page,
      as: :page,
      where: p.confluence_id == ^id and is_nil(p.deleted_at),
      select: %{
        id: p.id,
        space_id: p.space_id,
        confluence_id: p.confluence_id,
        type: p.type,
        title: p.title,
        slug: p.slug,
        body_text: p.body_text
      }
    )
    |> filtered(opts)
    |> Repo.one()
  end

  @doc "Blog posts of a space, newest first, as the overview's rail lists them."
  def blog_posts(space_id \\ nil, limit \\ 20, opts \\ []) do
    from(p in Page,
      as: :page,
      where: p.type == "blogpost" and is_nil(p.deleted_at),
      order_by: [desc: p.external_updated_at],
      limit: ^limit,
      select: %{
        id: p.id,
        space_id: p.space_id,
        confluence_id: p.confluence_id,
        type: p.type,
        title: p.title,
        slug: p.slug,
        author_name: p.author_name,
        external_updated_at: p.external_updated_at
      }
    )
    |> where_space(space_id)
    |> filtered(opts)
    |> Repo.all()
  end

  def backlinks(%Page{id: id}, opts \\ []) do
    from(p in Page,
      as: :page,
      join: l in assoc(p, :outgoing_links),
      where: l.target_page_id == ^id and is_nil(p.deleted_at),
      distinct: true,
      order_by: [asc: p.title],
      preload: [:space]
    )
    |> filtered(opts)
    |> Repo.all()
  end

  @doc """
  Resolves an attachment by the content it hangs off and its file name — the two
  things a Confluence download URL names.

  A page can link a file it does not own: attachments are shared across a space
  by pasting a link, and the URL then names the *other* page. The rendering of
  one page therefore needs an answer about attachments outside it, and this is
  that answer — the attachment plus what a reader route needs, or nil when the
  mirror does not hold the file or the page holding it has been trashed.
  """
  @spec attachment_ref(integer(), String.t()) :: map() | nil
  def attachment_ref(owner_confluence_id, filename) do
    from(a in Attachment,
      join: p in Page,
      on: p.id == a.page_id,
      join: s in Space,
      on: s.id == p.space_id,
      where:
        p.confluence_id == ^owner_confluence_id and a.filename == ^filename and
          is_nil(p.deleted_at),
      order_by: [asc: a.id],
      limit: 1,
      select: %{
        confluence_id: a.confluence_id,
        page_confluence_id: p.confluence_id,
        space_key: s.key,
        filename: a.filename
      }
    )
    |> Repo.one()
  end

  @doc """
  The attachment a Data Center body names by its page's title.

  DC renders a reference to a file as
  `/download/attachments/embedded-page/<space key>/<page title>/<file>`, naming
  the page rather than numbering it — and it names another page just as readily
  when the page embeds one. Resolving the title here keeps the picture inside the
  mirror instead of leaving the reader's browser to fetch it from the site.

  A page or a file the mirror does not hold answers `nil`, which the renderer
  reads as "this one is the site's".
  """
  @spec attachment_ref_on_page(String.t(), String.t(), String.t()) :: map() | nil
  def attachment_ref_on_page(space_key, title, filename) do
    case find_page_by_title(space_key, title) do
      {:ok, page} -> attachment_ref(page.confluence_id, filename)
      {:error, :not_found} -> nil
    end
  end

  @doc """
  Pages that link one of `confluence_ids` and could not resolve it.

  The links table is the mirror's own record of every `href` in every body, with
  the target's Confluence id beside it — set even when the target was not in the
  mirror, which is exactly the row that means "this link is waiting for that
  page". So the pages that need a second look are a lookup, not a scan of every
  body: no window, no cap, and no work at all when nothing arrived.

  Answers pairs of `{page, target_id}` so a caller can tell which arrival made
  the page worth asking again.
  """
  @spec unresolved_referrers([integer()]) :: [Page.t()]
  def unresolved_referrers([]), do: []

  def unresolved_referrers(confluence_ids) when is_list(confluence_ids) do
    ids =
      from(l in Link,
        join: p in assoc(l, :source_page),
        where:
          l.target_confluence_id in ^confluence_ids and is_nil(l.target_page_id) and
            is_nil(p.deleted_at),
        select: p.id
      )
      |> Repo.all()
      |> Enum.uniq()

    from(p in Page, where: p.id in ^ids, preload: [:space])
    |> Repo.all()
  end

  @doc """
  One page's identity for a link into it, or `nil` when the mirror has none.

  The same shape `page_index/0` hands a render, asked one id at a time: a repair
  pass over an already-rendered body holds no index and must not build one — it
  is one indexed lookup per link that needs answering.
  """
  @spec page_ref(integer() | String.t()) :: map() | nil
  def page_ref(confluence_id) when is_binary(confluence_id) do
    case Integer.parse(confluence_id) do
      {id, ""} -> page_ref(id)
      _not_an_id -> nil
    end
  end

  def page_ref(confluence_id) when is_integer(confluence_id) do
    from(p in Page,
      join: s in assoc(p, :space),
      where: p.confluence_id == ^confluence_id and is_nil(p.deleted_at),
      select: %{db_id: p.id, space_key: s.key, confluence_id: p.confluence_id, slug: p.slug}
    )
    |> Repo.one()
  end

  @doc """
  Marks the links of a repaired page whose targets the mirror now holds.

  A waiting link is a row with the target's Confluence id and no `target_page_id`:
  it is the mirror's note to itself that this body has to be asked again. Once a
  repair has rewritten the body, the note is answered — otherwise every later run
  would ask the same page again and again. A target nobody mirrored keeps its
  row, which is exactly what makes it repaired whenever it does arrive.
  """
  @spec settle_links(Page.t()) :: :ok
  def settle_links(%Page{} = page) do
    waiting =
      from(l in Link,
        where: l.source_page_id == ^page.id and is_nil(l.target_page_id),
        distinct: true,
        select: l.target_confluence_id
      )
      |> Repo.all()
      |> Enum.reject(&is_nil/1)

    Enum.each(waiting, fn confluence_id ->
      case page_ref(confluence_id) do
        %{db_id: db_id} ->
          from(l in Link,
            where:
              l.source_page_id == ^page.id and l.target_confluence_id == ^confluence_id and
                is_nil(l.target_page_id)
          )
          |> Repo.update_all(set: [target_page_id: db_id, updated_at: now()])

        nil ->
          :ok
      end
    end)

    :ok
  end

  @doc "Replaces a page's rendered body, leaving its text and search vector alone."
  @spec relink_body_export(Page.t(), String.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def relink_body_export(%Page{} = page, html) do
    case update_rendered(page, %{body_export: html}) do
      {:ok, _page} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  The links a page draws, in the order they appear.

  The rail shows a handful of them, so the window is asked of the database; a
  hub page with a thousand links is not worth a thousand rows per request.

  Options: `:limit` (default 12) and `:filter` — the restriction is applied to
  the page a link points at, through the `:page` binding on that left join, so a
  link whose target this reader may not open is never returned and the title it
  carries never leaves the database. A link with no target keeps its row: there
  is no page behind it to ask about.
  """
  def outgoing_links(%Page{id: id}, opts \\ []) do
    from(l in Link,
      left_join: t in assoc(l, :target_page),
      as: :page,
      where: l.source_page_id == ^id,
      order_by: [asc: l.inserted_at]
    )
    |> filtered(opts)
    |> limit_rows(Keyword.get(opts, :limit, 12))
    |> Repo.all()
  end

  def attachments(%Page{id: id}) do
    from(a in Attachment,
      where: a.page_id == ^id and is_nil(a.comment_id),
      order_by: [asc: a.filename]
    )
    |> Repo.all()
  end

  def get_attachment!(space_key, page_confluence_id, attachment_confluence_id, filename) do
    Repo.one!(
      from a in Attachment,
        join: p in assoc(a, :page),
        join: s in assoc(p, :space),
        where:
          s.key == ^String.upcase(space_key) and p.confluence_id == ^page_confluence_id and
            a.confluence_id == ^attachment_confluence_id and a.filename == ^filename and
            is_nil(p.deleted_at),
        preload: [page: :space]
    )
  end

  @doc """
  Attachments by their Confluence ids, with the page and space they hang off.

  An export reads a page's body once and then collects the files the body
  names, so this answers for the whole body in one statement instead of one per
  file.
  """
  @spec attachments_by_confluence_ids([String.t()]) :: [Attachment.t()]
  def attachments_by_confluence_ids([]), do: []

  def attachments_by_confluence_ids(ids) do
    from(a in Attachment,
      where: a.confluence_id in ^ids,
      order_by: [asc: a.filename, asc: a.confluence_id],
      preload: [page: :space]
    )
    |> Repo.all()
  end

  @doc """
  The comments on a page, oldest first.

  A deployment that does not publish comments (`CM_EXCLUDE_COMMENTS`) publishes
  none of them: this is the read every surface goes through — the page view, the
  Markdown and site exports, the API and the MCP tool — so the decision is made
  once, here, rather than at each call site. Search reads comments through its
  own statement and asks the same question itself (`Mirror.Search`).
  """
  def comments(%Page{id: id}) do
    if Publishing.exclude_comments?() do
      []
    else
      from(c in Comment,
        where: c.page_id == ^id and is_nil(c.deleted_at),
        order_by: [asc: c.external_created_at]
      )
      |> Repo.all()
    end
  end

  @doc """
  The last few pages that moved, newest first, as the rows a card draws.

  Two screens show these — the search box's empty state and the dashboard's
  "recent" list — and both draw a title, a space badge, a kind and an age. A whole
  page row is 36 kB of columns for eight of them on the mirror this was measured
  on, and it came with a second statement to preload the spaces; the card fields
  are 1 kB and the space key rides along in the same join.
  """
  def recent_pages(limit \\ 10) do
    from(p in Page,
      join: s in Space,
      on: s.id == p.space_id,
      where: is_nil(p.deleted_at),
      order_by: [desc: p.external_updated_at],
      limit: ^limit,
      select: %{
        id: p.id,
        space_id: p.space_id,
        space_key: s.key,
        space_name: s.name,
        confluence_id: p.confluence_id,
        type: p.type,
        title: p.title,
        slug: p.slug,
        author_name: p.author_name,
        external_updated_at: p.external_updated_at
      }
    )
    |> Repo.all()
  end

  def recent_pages_for_space(%Space{id: space_id}, limit, opts \\ []) do
    from(p in Page,
      as: :page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at),
      order_by: [desc: p.external_updated_at],
      limit: ^limit,
      select: %{
        id: p.id,
        space_id: p.space_id,
        confluence_id: p.confluence_id,
        type: p.type,
        title: p.title,
        slug: p.slug,
        external_updated_at: p.external_updated_at
      }
    )
    |> filtered(opts)
    |> Repo.all()
  end

  def count_pages(space_id) do
    Repo.one(
      from p in Page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        select: count(p.id)
    )
  end

  @doc "How many pages the mirror holds, across every space."
  def count_pages do
    Repo.one(from p in Page, where: is_nil(p.deleted_at), select: count(p.id))
  end

  @doc """
  Live pages of `space`, counted per content type.

  A verify pass compares these with what the site says it holds
  (`ConfluencePhxMirror.Sync.Reconcile`): when the two agree there is nothing to
  list, which is the whole reason the pass is cheap.
  """
  @spec count_pages_by_type(integer()) :: %{page: non_neg_integer(), blogpost: non_neg_integer()}
  def count_pages_by_type(space_id) do
    counts =
      from(p in Page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        group_by: p.type,
        select: {p.type, count(p.id)}
      )
      |> Repo.all()
      |> Map.new()

    %{page: Map.get(counts, "page", 0), blogpost: Map.get(counts, "blogpost", 0)}
  end

  @doc """
  Marks a page's comments, attachments and restrictions as read.

  A page's own version says nothing about its details: a reply arrives, a
  screenshot is pasted in, and the page stays at version 1. This stamp is what
  lets a later run ask "whose details have I never read?" and answer it.
  """
  def mark_details_synced(%Page{id: id}) do
    {1, _} =
      Repo.update_all(from(p in Page, where: p.id == ^id),
        set: [details_synced_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )

    :ok
  end

  @doc """
  Pages whose details have never been read, oldest first.

  `:limit` is required: this is a backlog, and a run works through a slice of
  it rather than reading a hundred thousand pages' comments in one go.
  """
  def pages_awaiting_details(limit) do
    from(p in Page,
      where: is_nil(p.deleted_at) and is_nil(p.details_synced_at),
      order_by: [asc: p.id],
      limit: ^limit,
      select: p.confluence_id
    )
    |> Repo.all()
  end

  @doc """
  The pages among `confluence_ids` whose details have never been read.

  This is the backlog narrowed to what the site says actually has comments or
  files, so an upgrade re-reads the pages that can be missing something instead
  of every page in the mirror.
  """
  def pages_awaiting_details_among(confluence_ids, limit) do
    from(p in Page,
      where:
        p.confluence_id in ^confluence_ids and is_nil(p.deleted_at) and
          is_nil(p.details_synced_at),
      order_by: [asc: p.id],
      limit: ^limit,
      select: p.confluence_id
    )
    |> Repo.all()
  end

  # ---------------------------------------------------------------------------
  # Catalogs (the Confluence-style browse views)
  # ---------------------------------------------------------------------------

  # The catalog queries themselves live in `ConfluencePhxMirror.Catalog`: they
  # are filtered and paged per reader, which is a different job from the point
  # lookups in this module.

  @doc """
  Content of one space, archived pages included.

  Options: `:type` (`"page"`, `"blogpost"` or `nil` for both), `:sort`
  (`:title` or `:updated`) and `:limit`.
  """
  def pages_in_space(space_id, opts \\ []) do
    sort = Keyword.get(opts, :sort, :title)
    limit = Keyword.get(opts, :limit)

    from(p in Page,
      where: p.space_id == ^space_id and is_nil(p.deleted_at),
      order_by: ^order_by(sort),
      preload: [:space]
    )
    |> where_type(Keyword.get(opts, :type))
    |> limit_rows(limit)
    |> Repo.all()
  end

  @doc "How many files a space holds, without reading them."
  def count_attachments_in_space(space_id, opts \\ []) do
    pages =
      from(p in Page,
        as: :page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        select: p.id
      )
      |> filtered(opts)

    from(a in Attachment,
      where: a.page_id in subquery(pages),
      select: count(a.id)
    )
    |> Repo.one()
  end

  @doc """
  Labels used in one space, with their page counts.

  Options: `:limit`, `:order` (`:name`, the default, or `:popular`) and
  `:filter`. Both the labels and their counts are computed over the pages the
  filter keeps, so a label that only a page the reader may not open carries does
  not appear — and a count does not include what its reader cannot read.
  """
  def labels_in_space(space_id, opts \\ []) do
    pages =
      from(p in Page,
        as: :page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        select: p.id
      )
      |> filtered(opts)

    from(l in Label,
      join: p in assoc(l, :pages),
      where: p.id in subquery(pages),
      group_by: l.id,
      select: {l.name, count(p.id)}
    )
    |> order_labels_in_space(Keyword.get(opts, :order, :name))
    |> limit_rows(Keyword.get(opts, :limit))
    |> Repo.all()
  end

  defp order_labels_in_space(query, :popular),
    do: order_by(query, [l], desc: count(l.id), asc: l.name)

  defp order_labels_in_space(query, _name), do: order_by(query, [l], asc: l.name)

  @doc """
  The labels each page of a space carries, as one light row per page and label.

  A labels list is names and counts and reads no bodies: the space's pages as two
  columns, then the label rows that hang off them. The page rows come back
  beside the labels rather than filtered here, because the caller that narrows
  them is the one that knows the audience (`Authorization.readable_alongside/2`).

  Options: `:limit` — pages to read. Past it the answer says `truncated?: true`
  instead of counting what it happened to see.
  """
  def space_labels(space_id, opts \\ []) do
    limit = Keyword.get(opts, :limit)

    pages =
      from(p in Page,
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        select: %{id: p.id, space_id: p.space_id}
      )
      |> limit_rows(limit && limit + 1)
      |> Repo.all()

    truncated? = is_integer(limit) and length(pages) > limit
    pages = if truncated?, do: Enum.take(pages, limit), else: pages

    labels =
      from(pl in "page_labels",
        join: l in Label,
        on: l.id == pl.label_id,
        where: pl.page_id in ^Enum.map(pages, & &1.id),
        select: %{page_id: pl.page_id, label: l.name}
      )
      |> Repo.all()

    %{pages: pages, labels: labels, truncated?: truncated?}
  end

  @doc """
  People who authored mirrored content, with page counts.

  Confluence's people directory is served from mirrored bylines rather than a
  separate user sync: the mirror never invents accounts it has not seen. The
  grouping is a pass over the pages table, so the answer is remembered until
  the content moves.
  """
  def authors(opts \\ []) do
    limit = Keyword.get(opts, :limit)

    Counters.fetch({:authors, limit}, fn ->
      from(p in Page,
        where: is_nil(p.deleted_at) and not is_nil(p.author_name),
        group_by: [p.author_name, p.author_account_id],
        order_by: [asc: p.author_name],
        select: %{
          name: p.author_name,
          account_id: p.author_account_id,
          pages: count(p.id),
          updated_at: max(p.external_updated_at)
        }
      )
      |> limit_rows(limit)
      |> Repo.all()
    end)
  end

  @doc "All content authored by one Confluence account."
  def pages_by_author(account_id) when is_binary(account_id) do
    from(p in Page,
      where: p.author_account_id == ^account_id and is_nil(p.deleted_at),
      order_by: [desc: p.external_updated_at],
      preload: [:space]
    )
    |> Repo.all()
  end

  @doc """
  Looks an identity up by Confluence account id: a byline first, then a member
  of a synced group.

  A group's member list is how the mirror learns about the people who never
  authored anything — the readers waiting to sign in — so their entry in the
  directory opens a page that says so rather than a 404.

  The question is asked of that account's own rows, not of `authors/1`: the
  directory's grouped pass over every page answers it for every author at once,
  and a body reading a handful of "authored by" macros paid for the whole
  directory once per macro (docs/performance.md).
  """
  @spec find_author(term()) :: map() | nil
  def find_author(account_id) do
    byline_identity(account_id) || named_identity(account_id) || group_member_identity(account_id)
  end

  # One author's byline as the directory would group it: the same two keys, the
  # same count, read from the index on `author_account_id` instead of a scan of
  # the pages table. Ordered by name so a person with two spellings of their
  # name resolves to the one the directory lists first.
  defp byline_identity(account_id) when is_binary(account_id) do
    from(p in Page,
      where:
        p.author_account_id == ^account_id and is_nil(p.deleted_at) and
          not is_nil(p.author_name),
      group_by: [p.author_name, p.author_account_id],
      order_by: [asc: p.author_name],
      limit: 1,
      select: %{
        name: p.author_name,
        account_id: p.author_account_id,
        pages: count(p.id),
        updated_at: max(p.external_updated_at)
      }
    )
    |> Repo.one()
  end

  defp byline_identity(_no_account_id), do: nil

  # What an older site writes when it has no account ids at all, and a caller may
  # then arrive with the name where an id would be.
  defp named_identity(name) when is_binary(name) do
    from(p in Page,
      where: is_nil(p.author_account_id) and p.author_name == ^name and is_nil(p.deleted_at),
      group_by: [p.author_name, p.author_account_id],
      limit: 1,
      select: %{
        name: p.author_name,
        account_id: p.author_account_id,
        pages: count(p.id),
        updated_at: max(p.external_updated_at)
      }
    )
    |> Repo.one()
  end

  defp named_identity(_no_name), do: nil

  defp group_member_identity(account_id) do
    from(m in GroupMember,
      where: m.account_id == ^account_id,
      group_by: [m.account_id],
      select: %{
        account_id: m.account_id,
        name: max(coalesce(m.display_name, m.account_id)),
        pages: 0,
        updated_at: type(^nil, :utc_datetime)
      }
    )
    |> Repo.one()
  end

  @doc """
  The name and picture the site publishes for one person, when the mirror has
  read them.

  `nil` is an ordinary answer: a person the mirror only knows from a byline has
  no row until a sync asks the site about them, and a source that cannot read
  people never fills one.
  """
  def find_person(account_id) when is_binary(account_id) and account_id != "" do
    Repo.get_by(Person, account_id: account_id)
  end

  def find_person(_account_id), do: nil

  @doc """
  Records the name of a person the mirror has only just been told about.

  A database cell names account ids, and a still cannot draw a name the mirror
  does not hold — so the sync asks the site and writes what it heard here. The
  write is insert-only: a row that already exists was filled by the people pass
  and carries a face, and overwriting it with a name alone would throw the
  picture away. `synced_at` stays empty on purpose, which is what makes the row
  due for the next people pass — that pass is where the face comes from.
  """
  def remember_person_name(account_id, name)
      when is_binary(account_id) and account_id != "" and is_binary(name) and name != "" do
    %Person{}
    |> Person.changeset(%{account_id: account_id, display_name: name})
    |> Repo.insert(on_conflict: :nothing, conflict_target: [:account_id])

    :ok
  end

  @doc """
  Whether `/people/:account_id` answers for this account.

  That page needs a byline on mirrored content or a group the sync read — the
  same two ways in `find_author/1` takes. Asked as existence checks because this
  is what a body's mentions are resolved with: a still can name forty people in
  one render, and `authors/1` is a grouped pass over every page. On the
  development mirror one mention answered from the directory cost 63 ms and one
  answered here costs 0.07 ms. Both ways in are listed, so the two functions
  cannot drift apart silently.
  """
  def person_page?(account_id) when is_binary(account_id) and account_id != "" do
    Repo.exists?(
      from p in Page, where: p.author_account_id == ^account_id and is_nil(p.deleted_at)
    ) or Repo.exists?(from m in GroupMember, where: m.account_id == ^account_id)
  end

  def person_page?(_account_id), do: false

  @doc """
  Whether some page of this mirror carries `name` as a label.

  A label row exists for every label a sync has seen, but a label is only worth
  an address while a page still carries it — a label page nobody is on is a
  dead end dressed as a taxonomy.
  """
  def label?(name) when is_binary(name) do
    normalised = Label.normalise(name)

    normalised != "" and
      Repo.exists?(
        from pl in "page_labels",
          join: l in Label,
          on: l.id == pl.label_id,
          join: p in Page,
          on: p.id == pl.page_id,
          where: l.name == ^normalised and is_nil(p.deleted_at)
      )
  end

  def label?(_name), do: false

  @doc """
  Records what the site said about a person: their name, and where their picture
  lives.

  One row per Confluence account, so a run replaces what a previous run wrote.
  This is not an account — a person who never signs in here still has a face.
  """
  def upsert_person(attrs) do
    attrs = Map.put(attrs, :updated_at, now())

    %Person{}
    |> Person.changeset(attrs)
    |> Repo.insert(
      on_conflict:
        {:replace,
         [
           :display_name,
           :avatar_blob_key,
           :avatar_media_type,
           :avatar_sha256,
           :synced_at,
           :updated_at
         ]},
      conflict_target: [:account_id]
    )
  end

  @doc """
  The people whose face and name the mirror should ask the site about.

  The bylines and comment authors are where a person is first named, so that is
  the set the sweep starts from. A person is due when the mirror has never asked,
  or asked longer ago than a week: a face changes rarely, and asking about
  everybody on every run is a request per person for a picture that did not move.
  """
  @person_refresh_seconds 7 * 24 * 60 * 60

  def people_to_visit(opts \\ []) do
    answered_since = DateTime.add(now(), -@person_refresh_seconds, :second)

    fresh =
      from(p in Person, where: p.synced_at > ^answered_since, select: p.account_id)
      |> Repo.all()
      |> MapSet.new()

    due = Enum.reject(known_identities(), &MapSet.member?(fresh, &1.account_id))

    case Keyword.get(opts, :limit) do
      :all -> due
      limit when is_integer(limit) -> Enum.take(due, limit)
      _unbounded -> due
    end
  end

  # ---------------------------------------------------------------------------
  # Dynamic content (macros Confluence resolves in the browser)
  # ---------------------------------------------------------------------------

  @doc """
  Pages carrying all (`:all`, the default) or any (`:any`) of `labels`.

  This is the mirror's own `content-by-label` resolver; the array operators are
  backed by GIN indexes, so it never walks the page table.
  """
  def pages_for_labels(labels, opts \\ []) do
    labels = labels |> Enum.map(&Label.normalise/1) |> Enum.reject(&(&1 == ""))

    if labels == [] do
      []
    else
      limit = Keyword.get(opts, :limit, 10)

      from(p in Page,
        where: is_nil(p.deleted_at),
        order_by: [desc: p.external_updated_at],
        limit: ^limit,
        preload: [:space]
      )
      |> where_labels(labels, Keyword.get(opts, :match, :all))
      |> where_space(Keyword.get(opts, :space_id))
      |> Repo.all()
    end
  end

  defp where_labels(query, labels, :any) do
    if ConfluencePhxMirror.Migration.postgres?() do
      where(query, [p], fragment("? && ?", p.labels, ^labels))
    else
      # `labels` is `text[]` on the deployment's Postgres and a JSON array in the
      # tool's SQLite, where "does this array contain" is `json_each` — the same
      # spelling `Search.Lite` uses for the same column. Both sides go through
      # `json_each`: the column because it holds the array, the wanted list
      # because a list parameter reaches SQLite as JSON text, and `IN (?)` would
      # compare one element against the whole list.
      where(
        query,
        [p],
        fragment(
          "EXISTS (SELECT 1 FROM json_each(?) AS page_label WHERE page_label.value IN (SELECT wanted.value FROM json_each(?) AS wanted))",
          p.labels,
          ^json_list(labels)
        )
      )
    end
  end

  defp where_labels(query, labels, _all) do
    if ConfluencePhxMirror.Migration.postgres?() do
      where(query, [p], fragment("? @> ?", p.labels, ^labels))
    else
      where(
        query,
        [p],
        fragment(
          "(SELECT count(DISTINCT value) FROM json_each(?) WHERE value IN (SELECT wanted.value FROM json_each(?) AS wanted)) = ?",
          p.labels,
          ^json_list(labels),
          ^length(labels)
        )
      )
    end
  end

  # The list as JSON text, which is what `json_each` parses on this engine.
  defp json_list(list), do: list |> JSON.encode_to_iodata!() |> IO.iodata_to_binary()

  @doc "Replaces the page's extracted `pageproperties` rows."
  def replace_properties(%Page{id: page_id}, properties, opts \\ []) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.transaction(fn ->
      # `:nothing_to_clear` — see `replace_labels/3`: either the page was inserted
      # by this run, or the chunk's presence read says it holds no property rows,
      # which is most pages of most sites.
      unless Keyword.get(opts, :nothing_to_clear, false) do
        Repo.delete_all(from p in PageProperty, where: p.page_id == ^page_id)
      end

      # One statement for the set, not one per key: a page carries a handful of
      # properties and each insert was a round trip of its own.
      Repo.insert_all(
        PageProperty,
        Enum.map(properties, fn property ->
          %{
            page_id: page_id,
            key: property.key,
            value: property.value,
            inserted_at: now,
            updated_at: now
          }
        end)
      )
    end)

    {:ok, properties}
  end

  @doc """
  What the mirror already holds under these pages: property rows, comments and
  files, one answer per page.

  Each of those is written as a whole set, so the writer opens by clearing what
  is there — and on most pages there is nothing. Asking once per chunk of pages
  (four `EXISTS` probes per page, answered from each child table's `page_id`
  index) lets those writers skip the `DELETE` and the read a file prune starts
  with, instead of each asking the database a question this one already answers.

  A page the mirror does not hold has no entry: `no_presence/0` is what to read
  for it, and it is also what a caller that did not look should pass on — the
  writers keep clearing when they are told nothing.
  """
  @spec detail_presence([integer()]) :: %{integer() => map()}
  def detail_presence([]), do: %{}

  def detail_presence(page_ids) do
    from(p in Page,
      as: :page,
      where: p.id in ^page_ids,
      select:
        {p.id,
         %{
           properties: exists(from(pr in PageProperty, where: pr.page_id == parent_as(:page).id)),
           comments: exists(from(c in Comment, where: c.page_id == parent_as(:page).id)),
           attachments: exists(from(a in Attachment, where: a.page_id == parent_as(:page).id))
         }}
    )
    |> Repo.all()
    |> Map.new(fn {id, presence} -> {id, flags(presence)} end)
  end

  @doc "What `detail_presence/1` says about a page it was not asked about."
  @spec no_presence() :: map()
  def no_presence, do: %{properties: false, comments: false, attachments: false}

  # `EXISTS` is a boolean on the server and 1 in the tool, the same difference
  # `Mirror.navigation_query/1` turns into a boolean for the sidebar.
  defp flags(presence), do: Map.new(presence, fn {key, value} -> {key, value in [true, 1]} end)

  @doc "Property rows of one page, ordered by key."
  def properties(%Page{id: page_id}) do
    from(p in PageProperty, where: p.page_id == ^page_id, order_by: [asc: p.key])
    |> Repo.all()
  end

  @doc """
  Data for a page-properties report: the pages of a space that declare
  properties, with the requested columns.

  Returns `%{columns: [String.t()], rows: [%{page: Page.t(), values: map()}]}`.
  Columns default to the keys actually present, alphabetically, capped at six.

  Options: `:limit` — how many rows to read, the first by title (default 50).
  """
  def property_report(space_id, columns \\ [], opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    pages =
      from(p in Page,
        join: property in assoc(p, :properties),
        where: p.space_id == ^space_id and is_nil(p.deleted_at),
        distinct: true,
        order_by: [asc: p.title],
        limit: ^limit,
        preload: [:space, :properties]
      )
      |> Repo.all()

    columns =
      case columns do
        [] ->
          pages
          |> Enum.flat_map(fn page -> Enum.map(page.properties, & &1.key) end)
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.take(6)

        columns ->
          columns
      end

    %{
      columns: columns,
      rows:
        Enum.map(pages, fn page ->
          %{page: page, values: Map.new(page.properties, &{&1.key, &1.value})}
        end)
    }
  end

  @doc """
  Pages whose rendered body contains a dynamic macro marker.

  Re-rendering these after content changes is how a static mirror keeps
  label-driven listings and property reports current without a browser.
  """
  def pages_with_dynamic_content(limit \\ 200) do
    from(p in Page,
      where: is_nil(p.deleted_at) and like(p.body_export, "%mirror-macro%"),
      order_by: [desc: p.external_updated_at],
      limit: ^limit,
      preload: [:space]
    )
    |> Repo.all()
  end

  defp where_type(query, nil), do: query
  defp where_type(query, type), do: where(query, [p], p.type == ^type)

  defp where_space(query, nil), do: query
  defp where_space(query, space_id), do: where(query, [p], p.space_id == ^space_id)

  defp order_by(:updated), do: [desc: :external_updated_at]
  defp order_by(_title), do: [asc: :title]

  defp limit_rows(query, nil), do: query
  defp limit_rows(query, limit), do: paged(query, limit, 0)

  @doc """
  What the mirror holds: spaces, pages, attachments, comments and labels — and
  what is in its trash.

  Aggregates over tables that grow with the site, so it is computed once per
  content version rather than once per request. The trash is part of the same
  answer because an operator asking "how big is this" is also asking "how much
  of it is deleted but not gone yet".
  """
  def stats do
    Counters.fetch(:stats, fn ->
      Repo.one(
        from(s in Space,
          where: is_nil(s.deleted_at),
          select: %{
            spaces: count(s.id),
            pages: fragment("(SELECT count(*) FROM pages WHERE deleted_at IS NULL)"),
            attachments: fragment("(SELECT count(*) FROM attachments)"),
            comments: fragment("(SELECT count(*) FROM comments WHERE deleted_at IS NULL)"),
            labels: fragment("(SELECT count(*) FROM labels)"),
            trashed_pages: fragment("(SELECT count(*) FROM pages WHERE deleted_at IS NOT NULL)"),
            trashed_spaces: fragment("(SELECT count(*) FROM spaces WHERE deleted_at IS NOT NULL)")
          }
        )
      )
    end)
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  @doc """
  Forgets every remembered total, for the next read to count again.

  The cache is keyed by the newest write in the mirror, and some writes are
  invisible to that key: a rolled-back transaction (the test suite's fixtures),
  a catalogue swapped for another file, and a purge that removes comments,
  attachments or labels without moving a page. Those callers know the totals are
  stale; this is how they say so.
  """
  @spec forget_totals() :: :ok
  def forget_totals, do: Counters.clear()

  @doc """
  Counts the totals now, so that the reader after a sync does not.

  A sync is what makes them stale, so it is the process that can pay for the
  scans instead of the first reader who arrives afterwards.
  """
  @spec warm_totals() :: :ok
  def warm_totals, do: Counters.warm()
end
