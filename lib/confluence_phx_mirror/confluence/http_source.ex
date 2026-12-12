defmodule ConfluencePhxMirror.Confluence.HttpSource do
  @moduledoc """
  Reads content from the Confluence Cloud REST API.

  Configuration (`config :confluence_phx_mirror, HttpSource` or environment):

    * `:base_url` – site URL, e.g. `https://acme.atlassian.net` or
      `https://acme.atlassian.net/wiki`
    * `:email` + `:api_token` – Atlassian API token credentials
      (`CM_ATL_EMAIL`, `CM_ATL_TOKEN`); a bearer token is used when no e-mail
      is configured
    * `:spaces` – `:all` or a list of space keys (`CM_SPACES=ENG,PROD`)
    * `:requests_per_second` / `:burst` – client-side rate limiting

  Every request is validated by `ConfluencePhxMirror.Confluence.SafeURL`
  (no redirects, same host only), rate limited, size capped and retried on
  transient errors. Content is fetched with `export_view` expanded, so the
  mirror gets Confluence's own macro rendering.

  Every attempt is also one line in the sync log (`/admin/sync-log`) and one
  tick in `Traffic`: method, path, status, size and latency on success, the
  reason and the wait before a retry, and the failure that ended it. That is
  the detail; `Traffic.describe/1` is the account a run ends with.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.{RateLimiter, RetryAfter, SafeURL, Traffic, WebAddress}
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync.Log
  alias ConfluencePhxMirror.Sync.SpaceScope

  @page_expand "body.storage,body.export_view,version,ancestors,metadata.labels,space,history"

  # What the same page looks like to somebody who never signed in: the markup a
  # stranger's browser would receive, which is the one a stored body must be when
  # a stranger may read it. Asked for in the same request — it costs a rendering,
  # not a round trip.
  @anonymous_expand "body.anonymous_export_view"

  @comment_expand "body.storage,body.export_view,version,history"

  # Content that hangs off a page. A container of one of these is the owner the
  # mirror needs; a container that is itself a comment has to be asked again.
  @page_types ["page", "blogpost"]

  # Confluence also lets a space hold files (logos, layout images). They belong
  # to no page, so the mirror has nowhere to put them.
  @space_types ["global", "personal"]

  # Client sizing is deployment config (CM_HTTP_*), not a code constant.
  defp page_limit, do: Settings.confluence_page_size()
  defp max_attempts, do: config()[:retries] || 3
  defp retry_backoff_ms, do: config()[:retry_backoff_ms] || 250

  # How long one request may sit waiting for a throttle to lift. A minute is a
  # normal Confluence Cloud window and worth sitting through; longer than that is
  # the run's business (see `retry_plan/2`).
  @max_retry_after_ms 60_000

  # ---------------------------------------------------------------------------
  # Source behaviour
  # ---------------------------------------------------------------------------

  @impl true
  def name, do: "confluence-http"

  @impl true
  def kind, do: :live

  @impl true
  def web_url, do: WebAddress.web_url(base_url())

  @impl true
  def spaces(_opts) do
    with {:ok, results} <-
           paginate_json("/space", %{
             "limit" => 100,
             "expand" => "description.plain,homepage,icon,metadata.labels"
           }) do
      {:ok, Enum.map(results, &parse_space(&1, base_url()))}
    end
  end

  @impl true
  def pages(space_key, opts) do
    # Confluence Cloud does not filter on a comma-separated type list (`type=page,
    # blogpost` silently returns nothing), so ask for one content type at a time.
    with {:ok, pages} <- paginate_json("/content", content_params(space_key, "page", opts)),
         {:ok, posts} <- paginate_json("/content", content_params(space_key, "blogpost", opts)) do
      {:ok, Enum.map(pages ++ posts, &parse_page(&1, space_key, base_url()))}
    end
  end

  defp content_params(space_key, type, opts) do
    %{
      "spaceKey" => space_key,
      "type" => type,
      "status" => "current",
      "limit" => page_limit(),
      "expand" => page_expand(opts)
    }
  end

  # Whether a body no reader has to be signed in for is asked for too. The caller
  # knows: it is the mirror's publishing rule, and one page's worth of it is
  # decided by the space the page is in.
  defp page_expand(opts) do
    if Keyword.get(opts, :anonymous_body?, false),
      do: @page_expand <> "," <> @anonymous_expand,
      else: @page_expand
  end

  # The id-only listing a verify pass uses: same pagination, no bodies, no
  # comments, no attachments, no expansion. Two requests per page of results
  # instead of two megabytes.
  @impl true
  def page_ids(space_key, _opts) do
    with {:ok, pages} <- paginate_json("/content", ids_params(space_key, "page")),
         {:ok, posts} <- paginate_json("/content", ids_params(space_key, "blogpost")) do
      {:ok,
       %{
         page: Enum.map(pages, &parse_id(&1["id"])),
         blogpost: Enum.map(posts, &parse_id(&1["id"]))
       }}
    end
  end

  defp ids_params(space_key, type) do
    %{"spaceKey" => space_key, "type" => type, "status" => "current", "limit" => page_limit()}
  end

  # How much a space holds, counted by the site rather than by reading it. CQL
  # is the one listing endpoint that answers with a total, and `limit=1` keeps
  # the answer down to a single row. A site that does not send the total says so
  # instead of being guessed at: the caller then lists the space.
  @impl true
  def counts(space_key, _opts) do
    with {:ok, pages} <- total_of(space_key, "page"),
         {:ok, posts} <- total_of(space_key, "blogpost") do
      {:ok, %{page: pages, blogpost: posts}}
    end
  end

  defp total_of(space_key, type) do
    cql = ~s(space="#{space_key |> to_string() |> String.replace("\"", "")}" and type=#{type})

    with {:ok, body} <- request_json("/content/search", %{"cql" => cql, "limit" => 1}) do
      case body["totalSize"] do
        total when is_integer(total) -> {:ok, total}
        _no_total -> {:error, :no_total}
      end
    end
  end

  @impl true
  def page(confluence_id, _opts) do
    path = "/content/#{confluence_id}"

    # Both renderings come back in the same answer: a single page's space is only
    # known once the answer arrives, and one page is one page.
    with {:ok, body} <- request_json(path, %{"expand" => page_expand(anonymous_body?: true)}) do
      {:ok, parse_page(body, space_key_of(body), base_url())}
    end
  end

  @impl true
  def comments(confluence_id, _opts) do
    path = "/content/#{confluence_id}/child/comment"

    with {:ok, results} <- paginate_json(path, %{"limit" => 100, "expand" => @comment_expand}),
         comments = Enum.map(results, &parse_comment(&1, confluence_id, base_url())),
         {:ok, files} <- comment_attachments(comments, confluence_id) do
      {:ok, Enum.map(comments, &Map.put(&1, :attachments, Map.get(files, &1.id, [])))}
    end
  end

  @impl true
  def attachments(confluence_id, _opts) do
    path = "/content/#{confluence_id}/child/attachment"

    with {:ok, results} <- paginate_json(path, %{"limit" => 100, "expand" => "version,metadata"}) do
      {:ok, Enum.map(results, &parse_attachment(&1, confluence_id))}
    end
  end

  @impl true
  def restrictions(confluence_id, _opts) do
    with {:ok, body} <-
           request_json("/content/#{confluence_id}/restriction/byOperation/read", %{}) do
      {:ok, parse_restrictions(body)}
    end
  end

  @impl true
  def space_icon(%{path: path}, _opts) when is_binary(path) do
    with {:ok, url} <- icon_url(path) do
      download_image(url)
    end
  end

  # Only `read` decides who may see the space; the other operations are about
  # writing, which a mirror never does.
  defp read_subjects(%{"operation" => %{"operation" => "read"}} = permission) do
    anonymous_subjects(permission) ++ user_subjects(permission) ++ group_subjects(permission)
  end

  defp read_subjects(_other_operation), do: []

  defp anonymous_subjects(permission) do
    if permission["anonymousAccess"] == true do
      [subject("anonymous", nil)]
    else
      []
    end
  end

  # One row per identifier the site gave, because a mirror account may know its
  # Atlassian id, its e-mail, or both — whichever it has is what matches.
  defp user_subjects(permission) do
    permission
    |> get_in(["subjects", "user", "results"])
    |> List.wrap()
    |> Enum.flat_map(fn user ->
      for key <- [user["accountId"], user["email"]], present?(key), do: subject("user", key)
    end)
  end

  defp group_subjects(permission) do
    permission
    |> get_in(["subjects", "group", "results"])
    |> List.wrap()
    |> Enum.flat_map(fn group ->
      # Confluence matches group names case-insensitively, so the stored key is
      # the normalised one the membership table uses too.
      if present?(group["name"]) do
        [subject("group", group["name"] |> String.trim() |> String.downcase())]
      else
        []
      end
    end)
  end

  defp subject(type, key), do: %{operation: "read", subject_type: type, subject_key: key}

  defp present?(value), do: is_binary(value) and value != ""

  # An uploaded space icon is an attachment of a hidden content record, and the
  # web path Confluence publishes (`/download/attachments/…`) only answers a
  # browser session — an API token gets a 401 there. The REST attachment link is
  # the one that accepts the token, so the published path is translated into it.
  # Anything else (a personal space's `/aa-avatar/…`) is fetched as published.
  defp icon_url(path) do
    case Regex.run(~r{^/download/attachments/(\d+)/([^?]+)}, path) do
      [_, content_id, filename] -> rest_attachment_url(content_id, filename)
      _other -> download_url(path, base_url())
    end
  end

  defp rest_attachment_url(content_id, filename) do
    path = "/content/#{content_id}/child/attachment"

    with {:ok, body} <- request_json(path, %{"filename" => URI.decode(filename)}) do
      case get_in(body, ["results", Access.at(0), "_links", "download"]) do
        download when is_binary(download) -> download_url(download, base_url())
        _missing -> {:error, :icon_not_found}
      end
    end
  end

  # Cloud does not serve `/space/{key}/permissions` (404), but it answers the
  # permissions on the space itself when they are expanded: each entry names an
  # operation and the subjects it applies to — people, groups, or anonymous —
  # which is Atlassian's grant model and exactly what a reader question needs.
  @impl true
  def space_permissions(space_key, _opts) when is_binary(space_key) and space_key != "" do
    with {:ok, body} <-
           request_json("/space/#{URI.encode_www_form(space_key)}", %{
             "expand" => "permissions"
           }) do
      {:ok, parse_space_permissions(body)}
    end
  end

  @doc """
  The `read` grants in a space's `?expand=permissions` answer.

  Only `read` decides who may see the space; the other operations are about
  writing, which a mirror never does. Each grant becomes one row per identifier
  the site gave, because a mirror account may know its Atlassian id, its e-mail,
  or both — whichever it has is what the reader check compares.
  """
  def parse_space_permissions(%{"permissions" => permissions}) do
    permissions
    |> List.wrap()
    |> Enum.flat_map(&read_subjects/1)
    |> Enum.uniq()
  end

  def parse_space_permissions(_no_permissions), do: []

  # Cloud removed "who is in this group" under a *name* (`/group/{name}/member`
  # answers 404 for a group that exists) and kept it under the group's id, which
  # is why the site's group list is read first. The person-first direction stays
  # too (`groups_of_account/2`): it is the one that works when a group's id is
  # not readable.
  @impl true
  def groups(_opts) do
    with {:ok, results} <- paginate_json("/group", %{"limit" => page_limit()}) do
      {:ok, Enum.map(results, &%{name: &1["name"], id: &1["id"]})}
    end
  end

  @impl true
  def each_group_member_page(%{id: id}, _opts, sink) when is_binary(id) do
    path = "/group/#{URI.encode_www_form(id)}/membersByGroupId"
    page_members(path, %{"limit" => page_limit()}, sink, 0)
  end

  def each_group_member_page(%{name: name}, _opts, _sink), do: {:error, {:no_group_id, name}}

  defp page_members(path, params, sink, count) do
    with {:ok, body} <- request_json(path, params) do
      members =
        body |> Map.get("results", []) |> Enum.map(&parse_member/1) |> Enum.reject(&is_nil/1)

      Enum.each(members, &sink_page(sink, &1))

      case get_in(body, ["_links", "next"]) do
        next when is_binary(next) -> page_members(next, %{}, sink, count + length(members))
        _ -> {:ok, count + length(members)}
      end
    end
  end

  # The sink takes a page; one member at a time would be one insert per person.
  defp sink_page(sink, member), do: sink.([member])

  # A group member carries whichever identifiers the site is willing to share.
  # An app account (a bot) has no address at all, so its id is its identity.
  defp parse_member(member) do
    %{
      account_id: member["accountId"],
      email: member["email"] |> blank(),
      display_name: member["displayName"]
    }
  end

  defp blank(""), do: nil
  defp blank(value), do: value

  @impl true
  def groups_of_account(account_id, _opts) when is_binary(account_id) and account_id != "" do
    with {:ok, results} <-
           paginate_json("/user/memberof", %{
             "accountId" => account_id,
             "limit" => page_limit()
           }) do
      {:ok, results |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1)}
    end
  end

  @impl true
  def user_status(account_id, _opts) when is_binary(account_id) and account_id != "" do
    with {:ok, body} <- request_json("/user?accountId=#{URI.encode_www_form(account_id)}", %{}) do
      {:ok,
       %{
         account_status: body["accountStatus"],
         email: body["email"],
         display_name: body["displayName"]
       }}
    end
  end

  # The same read, for the directory rather than for the account: the name the
  # site publishes, and the face it draws (`avatar/1` above, which fetches the
  # bytes the mirror stores). A picture that will not download is not a failed
  # person — the row is worth having without it, and the next sweep asks again.
  @impl true
  def person(account_id, _opts) when is_binary(account_id) and account_id != "" do
    with {:ok, body} <- request_json("/user?accountId=#{URI.encode_www_form(account_id)}", %{}) do
      {:ok, %{display_name: body["displayName"], avatar: picture(account_id)}}
    end
  end

  defp picture(account_id) do
    case avatar(account_id) do
      {:ok, image} -> image
      {:error, _unavailable} -> nil
    end
  end

  # The one settings endpoint Confluence Cloud answers with the site's own
  # configuration. `/settings` and `/settings/global` are Data Center's, and the
  # rest of the General configuration screen is read by the admin UI over
  # GraphQL with a browser session — see `ConfluencePhxMirror.SiteSettings`.
  @impl true
  def site_settings(_opts) do
    with {:ok, body} <- request_json("/settings/systemInfo", %{}) do
      {:ok,
       %{
         title: body["siteTitle"],
         locale: body["defaultLocale"],
         timezone: body["defaultTimeZone"]
       }}
    end
  end

  @impl true
  def attachment_data(attachment, _opts) do
    with {:ok, url} <- download_url(attachment.download_url, base_url()) do
      download(url)
    end
  end

  # Attachment bytes live behind a redirect on Confluence Cloud (the media API),
  # so the download is followed by hand: every hop has to stay on the site or on
  # an explicitly allowed Atlassian host.
  defp download(url), do: fetch_bytes(url, & &1.body)

  # A space icon needs its media type too: Confluence's icon path has no file
  # extension, so the answer's `content-type` is the only place it is said.
  defp download_image(url) do
    fetch_bytes(url, fn response ->
      %{body: response.body, media_type: media_type(response)}
    end)
  end

  # A person's face: `/aa-avatar/<account-id>` is a path below the wiki root, but
  # the site does not serve it — the path answers 302, to Gravatar or to
  # Atlassian's initials service. So the bytes are fetched here, once, and kept
  # beside the attachments (`Blobs.Key.person_avatar/2`). A URL left in a page
  # would send every *reader* to two third parties, and would show nothing at all
  # while the site is unreachable, which is the whole point of a mirror.
  #
  # The request leaves the site, so no credential goes with it; see
  # `credential_for/1`.
  defp avatar(account_id) when is_binary(account_id) and account_id != "" do
    with {:ok, url} <- download_url("/aa-avatar/" <> account_id, base_url()) do
      download_image(url)
    end
  end

  defp fetch_bytes(url, shape, attempt \\ 1) do
    with {:ok, response} <- request(:get, url, []) do
      cond do
        response.status in 200..299 ->
          {:ok, shape.(response)}

        response.status in [301, 302, 303, 307, 308] and attempt < 4 ->
          with {:ok, next} <- redirect_target(response, url),
               do: fetch_bytes(next, shape, attempt + 1)

        true ->
          {:error, {:http, response.status}}
      end
    end
  end

  defp media_type(response) do
    response.headers
    |> Map.get("content-type", [])
    |> List.wrap()
    |> List.first()
    |> case do
      nil -> "application/octet-stream"
      value -> value |> String.split(";") |> hd() |> String.trim()
    end
  end

  defp redirect_target(response, current) do
    with [location | _] <- List.wrap(response.headers["location"]),
         target = current |> URI.merge(location) |> URI.to_string(),
         true <- download_host?(target) do
      {:ok, target}
    else
      _ -> {:error, {:redirect_not_allowed, response.headers["location"]}}
    end
  end

  defp download_host?(url), do: url |> host_of() |> in_allowed(hosts())

  defp host_of(url), do: url |> URI.parse() |> Map.get(:host) || ""

  defp hosts do
    site = config()[:base_url] |> URI.parse() |> Map.get(:host)
    [site | List.wrap(config()[:download_hosts] || default_download_hosts())]
  end

  defp in_allowed(host, allowed) do
    Enum.any?(allowed, &same_host?(&1, host)) or Enum.any?(allowed, &under_host?(&1, host))
  end

  defp same_host?(suffix, host), do: is_binary(suffix) and suffix != "" and host == suffix

  defp under_host?(suffix, host),
    do: is_binary(suffix) and host != "" and String.ends_with?(host, "." <> suffix)

  # The media API sits on these domains; a deployment can narrow or extend it
  # with `:download_hosts`.
  defp default_download_hosts,
    do: ["atlassian.com", "atlassian.net", "atl-paas.net", "gravatar.com"]

  # Confluence hands out download links relative to the REST root
  # (`/rest/api/content/…/download`), and older exports use the web path
  # (`/download/attachments/…`). Each needs a different base — the one that
  # belongs to the client that read the record.
  defp download_url(path, base) when is_binary(path) do
    if String.starts_with?(path, "/rest/api"),
      do: build_url(path, %{}),
      else: SafeURL.resolve(WebAddress.url(path, base), base)
  end

  @impl true
  def changed_since(since, opts) do
    cql = ~s[lastmodified >= "#{format_cql_time(since)}" and type in (page, blogpost)]

    params = %{"cql" => cql, "limit" => page_limit(), "expand" => page_expand(opts)}

    with {:ok, results} <- paginate_json("/content/search", params) do
      allowed = SpaceScope.wanted()

      pages =
        results
        |> Enum.map(&parse_page(&1, space_key_of(&1), base_url()))
        |> Enum.filter(&SpaceScope.import?(allowed, &1.space_key))

      {:ok, pages}
    end
  end

  @doc """
  The pages whose comments or attachments moved since `since`.

  Every kind of content in Confluence has a version of its own, and a child's
  version does not bump its page's: a page can gain a reply and a screenshot and
  stay at version 1. A page-change window therefore never sees them, and a run
  that only asked for pages would miss a comment for good.

  The search index answers with the content that changed and its `container`
  says who owns it. A file pasted into a comment hangs off the *comment*, so the
  comment's own container is asked for. Files a space holds for its own layout
  have no page to belong to here; they are counted, not dropped in silence.

  `since` may be `nil`, which asks the same question without a window: that is
  how an upgraded mirror finds the pages that had children all along.
  """
  @impl true
  def touched_since(since, _opts) do
    params = %{"cql" => touched_cql(since), "limit" => page_limit(), "expand" => "container"}

    with {:ok, results} <- paginate_json("/content/search", params) do
      resolve_owners(results, %{
        pages: [],
        space_attachments: 0,
        comments: comment_owners(results)
      })
    end
  end

  # Comments name their page directly, so the ones that changed in this window
  # also answer for the files attached to them, without another request.
  defp comment_owners(results) do
    for %{"type" => "comment", "id" => id, "container" => %{"type" => type, "id" => page}} <-
          results,
        type in @page_types,
        into: %{},
        do: {to_string(id), parse_id(page)}
  end

  # `nil` asks the same question about all of time: what has children at all.
  # That is how an upgraded mirror finds the pages that had comments and files
  # before it knew to look for them.
  defp touched_cql(nil), do: "type in (comment, attachment)"

  defp touched_cql(since) do
    ~s[lastmodified >= "#{format_cql_time(since)}" and type in (comment, attachment)]
  end

  defp resolve_owners([], acc),
    do: {:ok, %{acc | pages: acc.pages |> Enum.reverse() |> Enum.uniq()}}

  defp resolve_owners([result | rest], acc) do
    case owner_page_id(result, acc.comments) do
      {:ok, nil} ->
        resolve_owners(rest, %{acc | space_attachments: acc.space_attachments + 1})

      {:ok, page_id} ->
        resolve_owners(rest, %{acc | pages: [page_id | acc.pages]})

      {:error, reason} ->
        {:error, {:unresolved_owner, result["id"], reason}}
    end
  end

  @doc """
  Who owns a piece of content the search index returned.

  `{:page, id}` is the page a run has to read again; `{:comment, id}` is a
  comment that owns it, whose own container has to be asked for; `:space` is a
  file a space keeps for its own layout, which has no page to belong to here.
  """
  def owner_of(%{"container" => %{"type" => type, "id" => id}}) when type in @page_types,
    do: {:page, parse_id(id)}

  def owner_of(%{"container" => %{"type" => "comment", "id" => id}}), do: {:comment, parse_id(id)}

  def owner_of(%{"container" => %{"type" => type}}) when type in @space_types, do: :space
  def owner_of(%{"container" => %{"type" => type}}), do: {:unexpected, type}
  def owner_of(_result), do: :no_container

  defp owner_page_id(result, known) do
    case owner_of(result) do
      {:page, page_id} ->
        {:ok, page_id}

      {:comment, comment_id} ->
        case Map.fetch(known, to_string(comment_id)) do
          {:ok, page_id} -> {:ok, page_id}
          :error -> comment_owner_page(comment_id)
        end

      :space ->
        {:ok, nil}

      {:unexpected, type} ->
        {:error, {:unexpected_container, type}}

      :no_container ->
        {:error, :no_container}
    end
  end

  defp comment_owner_page(comment_id) do
    case request_json("/content/#{comment_id}", %{"expand" => "container"}) do
      {:ok, %{"container" => %{"type" => type, "id" => id}}} when type in @page_types ->
        {:ok, parse_id(id)}

      {:ok, body} ->
        {:error, {:comment_container, body["container"]}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Every file attached to the page's comments, in one request: the search index
  # answers `container in (...)`, so a page with forty comments costs one call
  # rather than forty.
  defp comment_attachments([], _page_id), do: {:ok, %{}}

  defp comment_attachments(comments, page_id) do
    ids = Enum.map_join(comments, ", ", & &1.id)

    params = %{
      "cql" => "container in (#{ids}) and type = attachment",
      "limit" => page_limit(),
      "expand" => "container,version"
    }

    with {:ok, results} <- paginate_json("/content/search", params) do
      {:ok, group_comment_files(results, page_id)}
    end
  end

  @doc """
  Groups attachment search results by the comment that owns them.
  """
  def group_comment_files(results, page_id) do
    results
    |> Enum.map(fn result ->
      result
      |> parse_attachment(page_id)
      |> Map.put(:comment_id, parse_id(get_in(result, ["container", "id"])))
    end)
    |> Enum.group_by(& &1.comment_id)
  end

  # ---------------------------------------------------------------------------
  # Diagnostics
  # ---------------------------------------------------------------------------

  @doc """
  Verifies the configured URL and credentials against Confluence.

  Used by `mix confluence.probe`; never called by the sync itself.
  """
  def probe do
    with {:ok, base_url} <- configured_base_url(),
         {:ok, body} <- request_json("/user/current", %{}) do
      {:ok,
       %{
         base_url: base_url,
         display_name: body["displayName"],
         email: body["email"],
         account_id: body["accountId"]
       }}
    end
  end

  @doc """
  The same question about a connection that is not saved yet.

  The tool's connection form asks *does what I typed work, and as whom?* before
  it writes anything, so these settings are handed to this client for the length
  of this call and nowhere else: a probe must never be the credentials a sync
  running beside the form is sending.
  """
  @spec probe(keyword()) :: {:ok, map()} | {:error, term()}
  def probe(settings) when is_list(settings), do: for_one_call(settings, &probe/0)

  # The calling process holds the settings, not the environment: the client
  # reads `config/0` per request, and this is the one caller whose request is
  # about another site.
  defp for_one_call(settings, fun) do
    key = {__MODULE__, :config}
    previous = Process.get(key)

    Process.put(
      key,
      Keyword.merge(Application.get_env(:confluence_phx_mirror, __MODULE__, []), settings)
    )

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  defp configured_base_url do
    case config()[:base_url] do
      url when is_binary(url) and url != "" -> {:ok, url}
      _ -> {:error, :missing_base_url}
    end
  end

  # ---------------------------------------------------------------------------
  # Parsing
  # ---------------------------------------------------------------------------

  @doc """
  One space, as the mirror needs it.

  The site is an argument: an address belongs to the install that answered, and
  the two clients are configured separately (`Confluence.WebAddress`).
  """
  def parse_space(content, base) do
    site = WebAddress.site_of(content["_links"], base)

    %{
      key: content["key"],
      name: content["name"],
      type: content["type"] || "global",
      description: get_in(content, ["description", "plain", "value"]),
      homepage_id: parse_id(get_in(content, ["homepage", "id"])),
      icon: parse_icon(content["icon"]),
      labels: parse_space_labels(get_in(content, ["metadata", "labels", "results"])),
      url: WebAddress.url(content["_links"]["webui"], site)
    }
  end

  # The icon is a relative path below the wiki root; personal spaces use the
  # owner's avatar there. A space without an icon answers null.
  defp parse_icon(%{"path" => path}) when is_binary(path), do: %{path: path}
  defp parse_icon(_missing), do: nil

  # A space's own labels come in three prefixes: `team` (a category, shown in the
  # directory), `global` (labels of the content in it) and `my` (the calling
  # reader's own, e.g. their star). Only the categories belong to the space.
  defp parse_space_labels(results) when is_list(results) do
    for %{"prefix" => "team", "name" => name} <- results, is_binary(name), do: name
  end

  defp parse_space_labels(_missing), do: []

  @doc false
  def parse_restrictions(body) do
    restrictions = body["restrictions"] || %{}

    subjects(
      get_in(restrictions, ["user", "results"]) || [],
      "user",
      &(&1["email"] || &1["accountId"])
    ) ++
      subjects(
        get_in(restrictions, ["group", "results"]) || [],
        "group",
        &(&1["name"] || &1["id"])
      )
  end

  defp subjects(entries, subject_type, key_of) do
    for entry <- entries,
        key = key_of.(entry),
        is_binary(key),
        do: %{subject_type: subject_type, subject_key: key}
  end

  @doc false
  def parse_page(content, space_key, base) do
    ancestors =
      for ancestor <- text(content, "ancestors", []), id = parse_id(ancestor["id"]), do: id

    site = WebAddress.site_of(content["_links"], base)

    %{
      id: parse_id(content["id"]),
      type: text(content, "type", "page"),
      status: text(content, "status", "current"),
      # "live" for a live doc; absent for an ordinary page.
      subtype: content["subtype"],
      title: text(content, "title", "Untitled"),
      space_key: space_key,
      parent_id: List.last(ancestors),
      ancestors: ancestors,
      version: parse_version(content["version"]),
      body: %{
        storage: get_in(content, ["body", "storage", "value"]),
        export_view: get_in(content, ["body", "export_view", "value"]),
        anonymous_export_view: get_in(content, ["body", "anonymous_export_view", "value"])
      },
      labels: Enum.map(get_in(content, ["metadata", "labels", "results"]) || [], & &1["name"]),
      url: WebAddress.url(content["_links"]["webui"], site),
      created_at: parse_time(content["history"] && content["history"]["createdDate"]),
      updated_at:
        parse_time(
          get_in(content, ["version", "when"]) ||
            (content["history"] && content["history"]["lastUpdated"])
        )
    }
  end

  # A body field that may be absent or null takes its default.
  defp text(map, key, default), do: map[key] || default

  defp parse_version(nil), do: %{number: 1, message: nil, when: nil, by: %{}}

  defp parse_version(version) do
    %{
      number: version["number"] || 1,
      message: version["message"],
      when: parse_time(version["when"]),
      by: %{
        display_name: get_in(version, ["by", "displayName"]),
        account_id: get_in(version, ["by", "accountId"])
      }
    }
  end

  @doc """
  One comment, as the mirror needs it: its own version, who wrote it and when,
  and the files it carries.
  """
  def parse_comment(content, page_id, base) do
    site = WebAddress.site_of(content["_links"], base)

    parent_id =
      content
      |> Map.get("ancestors", [])
      |> List.last()
      |> case do
        %{"id" => id} -> parse_id(id)
        _ -> nil
      end

    version = content["version"] || %{}

    %{
      id: parse_id(content["id"]),
      page_id: page_id,
      parent_id: parent_id,
      author: get_in(version, ["by", "displayName"]),
      author_account_id: get_in(version, ["by", "accountId"]),
      body_export: get_in(content, ["body", "export_view", "value"]),
      # Emoji from Confluence's own set survive the export as a shortcode text;
      # the storage is the only place that says they were emoticons.
      body_storage: get_in(content, ["body", "storage", "value"]),
      version_number: version["number"],
      created_at: parse_time(get_in(content, ["history", "createdDate"]) || version["when"]),
      updated_at: parse_time(version["when"]),
      url: WebAddress.url(content["_links"]["webui"], site)
    }
  end

  defp parse_attachment(content, page_id) do
    %{
      id: to_string(content["id"]),
      page_id: page_id,
      filename: content["title"],
      media_type: get_in(content, ["extensions", "mediaType"]) || "application/octet-stream",
      byte_size: get_in(content, ["extensions", "fileSize"]),
      version: get_in(content, ["version", "number"]) || 1,
      download_url: content["_links"]["download"],
      updated_at: parse_time(get_in(content, ["version", "when"]))
    }
  end

  defp space_key_of(content) do
    cond do
      is_binary(get_in(content, ["space", "key"])) ->
        content["space"]["key"]

      is_binary(get_in(content, ["_expandable", "space"])) ->
        content["_expandable"]["space"] |> Path.basename()

      true ->
        nil
    end
  end

  defp parse_id(nil), do: nil
  defp parse_id(id) when is_integer(id), do: id
  defp parse_id(id) when is_binary(id), do: String.to_integer(id)

  defp parse_time(nil), do: nil

  defp parse_time(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP
  # ---------------------------------------------------------------------------

  defp paginate_json(path, params), do: paginate(path, params, [])

  # Chunks are kept whole and joined once at the end. `acc ++ results` per page
  # copies every result collected so far, which is quadratic in the number of
  # chunks: a space of 300k pages is three thousand pages of results, and the
  # copying alone dominated the read.
  defp paginate(path, params, chunks) do
    with {:ok, body} <- request_json(path, params) do
      results = body["results"] || []
      chunks = [results | chunks]

      case get_in(body, ["_links", "next"]) do
        next when is_binary(next) -> paginate(next, %{}, chunks)
        _ -> {:ok, chunks |> Enum.reverse() |> Enum.concat()}
      end
    end
  end

  @doc """
  The record behind a database: its title, status and links.

  Its rows are a different resource — `/wiki/api/v2/databases/{id}/entries`, with
  `/fields` naming the columns — and the content body carries none of them. The
  record is what lets a page name the database it embeds rather than say "this is
  a database" about a box with nothing in it.
  """
  @spec database_record(String.t()) :: {:ok, map()} | {:error, term()}
  def database_record(url) when is_binary(url) do
    with {:ok, id} <- database_id(url) do
      # REST v2 sits beside the v1 root this module otherwise speaks to, so the
      # address is built whole and handed to `build_url` as an absolute URL.
      request_json(WebAddress.origin(base_url()) <> "/wiki/api/v2/databases/" <> id, %{})
    end
  end

  # The address the page recorded, e.g.
  # `https://site/wiki/spaces/MFS/database/29163537`.
  defp database_id(url) do
    with %URI{path: path} when is_binary(path) <- URI.parse(url),
         [id] when id != "" <- Regex.run(~r{/database/([0-9]+)$}, path, capture: :all_but_first) do
      {:ok, id}
    else
      _not_a_database -> {:error, {:not_a_database, body_snippet(url)}}
    end
  end

  # How many rows a still draws. A database is a scrollable screen, not a page:
  # past a couple of dozen rows the table stops being something a reader takes
  # in, and the link is the honest way to the rest.
  @database_rows 20

  @doc """
  The database behind an embed, as much as a still can draw: its title, its
  columns in the order the database keeps them, and the first rows.

  Two things this deliberately is not:

    * **the embedded view.** A view's filters, sorting, grouping and hidden
      columns are not exposed by the API (`/views` answers an id, a name and a
      type, and nothing else), and `/entries` is documented as database-wide. So
      the still is the whole table, and it says so rather than pretending to be
      the view somebody configured.
    * **a way around restrictions.** A database can be restricted more narrowly
      than the page embedding it, and the graph carries no flag for that. The v1
      restriction record does answer for a database, so any restriction at all
      means the rows are not read: a stored body is served to every reader of
      the page, and guessing the audience is not this module's call.

  An `{:error, {:restricted, record}}` carries the record so the page can still
  name the database it embeds.
  """
  @spec database_table(String.t()) :: {:ok, map()} | {:error, term()}
  def database_table(url) when is_binary(url) do
    with {:ok, id} <- database_id(url),
         {:ok, record} <- database_record(url),
         :ok <- unrestricted(id, record),
         {:ok, fields} <- database_fields(id),
         {:ok, entries} <- database_entries(id) do
      {:ok, table(record, fields, entries)}
    end
  end

  defp table(record, fields, entries) do
    drawn = Enum.take(entries.rows, @database_rows)

    %{
      "title" => record["title"],
      "fields" => Enum.map(fields, &Map.take(&1, ["id", "name", "type"])),
      "entries" => Enum.map(drawn, &Map.take(&1, ["values"])),
      "truncated" => length(entries.rows) > @database_rows or entries.more
    }
  end

  # Any user or group named on any operation means the database is narrower than
  # the site — and a reader of the page may not be in that set. A record this
  # module cannot read is refused the same way: fail closed, draw nothing.
  defp unrestricted(id, record) do
    with {:ok, operations} <- request_json("/rest/api/content/" <> id <> "/restriction", %{}) do
      if restricted?(operations), do: {:error, {:restricted, record}}, else: :ok
    end
  end

  # Only the `read` operation matters: `update` restrictions gate editing, and a
  # stored body is read. A record in a shape this module does not know is refused
  # the same way, because guessing is how a restricted row ends up in a body
  # every reader of the page receives.
  defp restricted?(%{"results" => operations}) when is_list(operations) do
    case Enum.find(operations, &match?(%{"operation" => "read"}, &1)) do
      nil ->
        operations != []

      %{"restrictions" => restrictions} when is_map(restrictions) ->
        Enum.any?(["user", "group"], &named?(&1, restrictions))

      _unreadable ->
        true
    end
  end

  defp restricted?(_unexpected), do: true

  defp named?(who, restrictions) do
    case Map.get(restrictions, who) do
      %{"size" => size} when is_integer(size) -> size > 0
      _unknown_shape -> true
    end
  end

  # Every column, in the user-defined order the endpoint promises, across as
  # many pages as it takes. A column list is short; the cursor is still followed
  # because a still missing a column is worse than one more request.
  defp database_fields(id) do
    fields(WebAddress.origin(base_url()) <> "/wiki/api/v2/databases/" <> id <> "/fields", [])
  end

  # Cursor paging for the column list: `_links.next` is the API's own path, and
  # the next page is followed with its cursor rather than rebuilt here.
  defp fields(url, acc) do
    with {:ok, body} <- request_json(url, %{}) do
      acc = acc ++ (body["results"] || [])

      case get_in(body, ["_links", "next"]) do
        next when is_binary(next) -> fields(next_url(next), acc)
        _last_page -> {:ok, acc}
      end
    end
  end

  defp database_entries(id) do
    path = WebAddress.origin(base_url()) <> "/wiki/api/v2/databases/" <> id <> "/entries"

    with {:ok, body} <- request_json(path, %{"limit" => @database_rows + 1}) do
      {:ok, %{rows: body["results"] || [], more: get_in(body, ["meta", "hasMore"]) == true}}
    end
  end

  # A `next` link is the API's own path; the v2 resources sit outside the REST
  # root this module otherwise speaks to, so it is made absolute here.
  defp next_url(next) when is_binary(next) do
    if String.starts_with?(next, ["http://", "https://"]),
      do: next,
      else: WebAddress.origin(base_url()) <> next
  end

  # ── Whiteboards ──────────────────────────────────────────────────────────

  @doc """
  The document behind a whiteboard, or why it could not be read.

  A board is a canvas, so no REST representation carries it: `body.export_view`
  holds an unknown-macro placeholder and there is no export endpoint at all
  (create / get-metadata / delete is the whole Whiteboard API). The document does
  exist, though, over the GraphQL gateway, as `WHITEBOARD_DOC_FORMAT` — this is
  the read that makes a board renderable without a browser.

  Two reads: the content record for the board's `ari` (the ARI is what the graph
  is keyed by), then the query itself. The query travels as variables, never as
  interpolated text — the address came out of a page's storage.
  """
  @spec whiteboard_document(String.t()) :: {:ok, map()} | {:error, term()}
  def whiteboard_document(url) when is_binary(url) do
    with {:ok, id} <- whiteboard_id(url),
         {:ok, ari} <- content_ari(id),
         {:ok, payload} <- graphql_whiteboard(ari),
         {:ok, value} <- whiteboard_value(payload) do
      decode_json(value)
    end
  end

  # The address the page recorded, e.g.
  # `https://site/wiki/spaces/MFS/whiteboard/28344336`; anything else is not a
  # board and does not deserve a request.
  defp whiteboard_id(url) do
    with %URI{path: path} when is_binary(path) <- URI.parse(url),
         [id] when id != "" <- Regex.run(~r{/whiteboard/([0-9]+)$}, path, capture: :all_but_first) do
      {:ok, id}
    else
      _not_a_board -> {:error, {:not_a_whiteboard, body_snippet(url)}}
    end
  end

  defp content_ari(id) do
    with {:ok, content} <- request_json("/content/" <> id, %{}) do
      ari_of(content)
    end
  end

  # The ARI is what the graph is keyed by, and nothing else in the record will
  # do: a record without one is not a board, however it is shaped.
  defp ari_of(%{"ari" => ari}) when is_binary(ari) and ari != "", do: {:ok, ari}
  defp ari_of(_content), do: {:error, :no_ari}

  defp graphql_whiteboard(ari) do
    graphql_node(
      ari,
      "... on ConfluenceWhiteboard { body { whiteboardDocFormat { representation value } } }"
    )
  end

  defp whiteboard_value(%{
         "data" => %{
           "node" => %{"body" => %{"whiteboardDocFormat" => %{"value" => value}}}
         }
       })
       when is_binary(value),
       do: {:ok, value}

  defp whiteboard_value(%{"errors" => [%{"message" => message} | _rest]}),
    do: {:error, {:graphql, message}}

  defp whiteboard_value(_payload), do: {:error, :no_whiteboard_document}

  # ── Slides ───────────────────────────────────────────────────────────────

  @doc """
  The record behind a slide deck: its title, version and links, or why it could
  not be read.

  A deck is the one native embed with nothing to read but its record. A deck is a
  canvas Confluence paints in its own app, and the graph's `ConfluenceSlide`
  node has no body — there is no `ConfluenceSlideBody` type in the schema at all,
  while `ConfluenceWhiteboardBody` exists — and no export endpoint returns one.
  The version is asked for because the card says which copy a reader is looking
  at.

  Two reads, exactly as for a board: the content record for the deck's `ari`,
  then a query keyed by it.
  """
  @spec slide_record(String.t()) :: {:ok, map()} | {:error, term()}
  def slide_record(url) when is_binary(url) do
    with {:ok, id} <- slide_id(url),
         {:ok, ari} <- content_ari(id),
         {:ok, payload} <- graphql_slide(ari) do
      slide_value(payload)
    end
  end

  # The address the page recorded, e.g.
  # `https://site/wiki/spaces/MFS/slides/29163538`. Confluence calls the content
  # type `slide` in CQL and in ARIs while its generic-content API says `slides`,
  # so both spellings of the path are read: a page written by either is the same
  # deck.
  defp slide_id(url) do
    with %URI{path: path} when is_binary(path) <- URI.parse(url),
         [id] when id != "" <- Regex.run(~r{/slides?/([0-9]+)$}, path, capture: :all_but_first) do
      {:ok, id}
    else
      _not_a_slide -> {:error, {:not_a_slide, body_snippet(url)}}
    end
  end

  defp graphql_slide(ari) do
    graphql_node(
      ari,
      "... on ConfluenceSlide { title latestVersion { number createdAt } links { webUi } }"
    )
  end

  # The gateway answers a query keyed by an ARI. The fragment is a literal written
  # here; only the ARI travels — as a variable, because it came out of a page.
  defp graphql_node(ari, fragment) do
    query = """
    query node($ari: ID!) {
      node(id: $ari) {
        #{fragment}
      }
    }
    """

    with {:ok, url} <-
           SafeURL.resolve(WebAddress.origin(base_url()) <> "/gateway/api/graphql", base_url()) do
      request_json(:post, url, json: %{"query" => query, "variables" => %{"ari" => ari}})
    end
  end

  # A title is the one thing the page needs, so a node without one is refused
  # rather than carried around and read as a nameless deck.
  defp slide_value(%{"data" => %{"node" => %{"title" => title} = node}})
       when is_binary(title) and title != "",
       do: {:ok, node}

  defp slide_value(%{"errors" => [%{"message" => message} | _rest]}),
    do: {:error, {:graphql, message}}

  defp slide_value(_payload), do: {:error, :no_slide_record}

  # The guard behind the warning above `request/4`: only a GraphQL `query` may
  # travel in a POST body, and a mutation is refused by name.
  defp query_document?(options) do
    case Keyword.get(options, :json) do
      %{"query" => query} when is_binary(query) ->
        if Regex.match?(~r/\b(mutation|subscription)\b/i, query) do
          {:error, {:not_a_query, :mutation_refused}}
        else
          :ok
        end

      _not_a_graphql_body ->
        {:error, {:not_a_query, :no_query_document}}
    end
  end

  defp request_json(path, params) do
    with {:ok, url} <- build_url(path, params) do
      json_request(url)
    end
  end

  defp json_request(url, payload \\ nil) do
    options = if payload, do: [json: payload], else: []
    request_json(:get, url, options)
  end

  defp request_json(method, url, options) do
    with {:ok, response} <- request(method, url, options) do
      cond do
        response.status in 200..299 and response.body in ["", nil] ->
          {:ok, %{}}

        response.status in 200..299 ->
          decode_json(response.body)

        response.status == 401 ->
          {:error, {:unauthorized, body_snippet(response.body)}}

        # Confluence answers 403 both for a wrong token and for a token whose
        # account cannot read the site, so the message has to name both.
        response.status == 403 ->
          {:error, {:forbidden, body_snippet(response.body)}}

        response.status == 404 ->
          {:error, :not_found}

        true ->
          {:error, {:http, response.status, body_snippet(response.body)}}
      end
    end
  end

  defp build_url(path, params) do
    # Confluence's own links (`_links.next`, attachment downloads) are relative to
    # the REST root and already carry `/rest/api`; the base below adds it.
    path = String.replace_prefix(path, "/rest/api", "")

    url =
      if String.starts_with?(path, ["http://", "https://"]) do
        path
      else
        api_base() <> path
      end

    url = if params == %{}, do: url, else: url <> "?" <> URI.encode_query(params)
    SafeURL.resolve(url, config()[:base_url])
  end

  # ╔══════════════════════════════════════════════════════════════════════╗
  # ║  ⚠⚠⚠  THE ONLY PLACE THIS MODULE CAN SEND A NON-GET  ⚠⚠⚠             ║
  # ║  READ THIS BEFORE ADDING A CALLER                                    ║
  # ╚══════════════════════════════════════════════════════════════════════╝
  #
  # This mirror reads a site and never writes to it. That used to be enforced by
  # the verb alone — the head said `:get`, and a write was "not something this
  # module declines to do, it is something it cannot say".
  #
  # Confluence's GraphQL gateway broke that shortcut: a *query* is a read, but it
  # is answered only over POST (a GET comes back 415 Unsupported Media Type). So
  # the verb no longer carries the guarantee, and the guarantee is now said out
  # loud, in three parts:
  #
  #   1. `:post` is accepted HERE and nowhere else in the module.
  #   2. The body must be a GraphQL document whose text is a `query`.
  #   3. A document mentioning `mutation` or `subscription` is refused before the
  #      request leaves this process — see `query_document?/1` below.
  #
  # Everything else — a REST write, a form post, any body that is not a GraphQL
  # query — comes back as `{:error, {:not_a_query, reason}}` and never touches
  # the network. If a future caller needs another POST, that is a change to this
  # comment and to `query_document?/1`, not a new clause somewhere else.
  defp request(method, url, options, attempt \\ 1)

  # One attempt, one line in the sync log, one tick in `Traffic`. The line is
  # written when the answer is in, which is what gives it a status and a
  # latency; a call that will be retried says so and how long it will wait.
  defp request(:get = method, url, options, attempt),
    do: perform(new_call(method, url, options, attempt))

  defp request(:post, url, options, attempt) do
    with :ok <- query_document?(options), do: perform(new_call(:post, url, options, attempt))
  end

  # One request, as the retry chain hands it back to itself: what it asks for,
  # and which attempt this is. Together in a map because four positional
  # arguments travelling through four functions is where the wrong one ends up.
  defp new_call(method, url, options, attempt) do
    %{method: method, url: url, options: options, attempt: attempt}
  end

  defp perform(call) do
    {:ok, waited_ms} = RateLimiter.acquire()
    Traffic.throttled(waited_ms)

    {extra_headers, request_options} = Keyword.pop(call.options, :headers, [])

    defaults = [
      headers: credential_for(call.url) ++ extra_headers,
      receive_timeout: config()[:request_timeout_ms] || 30_000,
      connect_options: [timeout: config()[:connect_timeout_ms] || 10_000],
      redirect: false,
      retry: false,
      decode_body: false
    ]

    # `:req_options` lets a deployment (or a test) supply transport options such
    # as a stubbed plug; anything set here wins over the defaults above.
    request =
      [method: call.method, url: call.url] ++
        defaults ++ request_options ++ (config()[:req_options] || [])

    started = now_ms()

    case Req.request(request) do
      {:ok, %Req.Response{} = response} ->
        settle(call, response, now_ms() - started, waited_ms)

      {:error, reason} ->
        transport_failed(call, reason, waited_ms)
    end
  end

  defp settle(call, response, duration_ms, waited_ms) do
    facts = %{
      status: response.status,
      ms: duration_ms,
      bytes: body_size(response),
      attempt: call.attempt,
      waited: waited_ms,
      said: said(response)
    }

    Traffic.request(response.status, duration_ms, facts.bytes)
    Traffic.slowest(call_label(call), duration_ms)

    if retryable?(response) and call.attempt < max_attempts() do
      retry(call, facts, RetryAfter.wait(response.headers), response.status)
    else
      # A 404 is how the site says "no such page or group", and the sync handles
      # that as an answer, so it is not a failed call. Anything else that ends
      # the retry loop without content is.
      if response.status >= 400 and response.status != 404,
        do: Traffic.failed(response.status)

      store(call, response, facts)
    end
  end

  defp store(call, response, facts) do
    case check_size(response) do
      {:ok, %Req.Response{} = response} ->
        log_call(level_for(response.status), call, facts, said(response))
        {:ok, response}

      {:error, {:body_too_large, size, limit} = reason} ->
        Traffic.failed(:body_too_large)

        log_call(
          :error,
          call,
          facts,
          "body of #{size} bytes is over the #{limit} byte cap"
        )

        {:error, reason}
    end
  end

  defp retry(call, facts, ask, status) do
    case retry_plan(call.attempt, ask) do
      {:wait, wait_ms} ->
        Traffic.retry()

        # A `429` was the site answering the client, so every worker waits, not
        # just the one that read it. Four workers each retrying their own
        # throttle is four times the pressure that caused it.
        if status == 429, do: RateLimiter.pause(wait_ms)

        note =
          "retrying in #{wait_ms} ms (attempt #{call.attempt + 1} of #{max_attempts()})" <>
            throttle_note(status, ask) <> (facts[:said] || "")

        log_call(:warn, call, facts, note)

        # A pause that only applies to the *next* run is a pause a request
        # sleeping through a minute of backoff never notices.
        if Settings.sync_paused?() do
          {:error, {:paused, Settings.paused_sentence()}}
        else
          Process.sleep(wait_ms)
          request(call.method, call.url, call.options, call.attempt + 1)
        end

      {:throttled, seconds} ->
        # The site asked to be left alone for longer than a request may sit
        # still. Sleeping through it is what turned a throttle into a sync that
        # ran for an hour with nothing to show — so the number goes to the
        # caller, and the run decides to come back rather than to wait.
        Traffic.failed(:throttled)

        log_call(
          :error,
          call,
          facts,
          "throttled for #{seconds}s; not waiting that long inside a request" <>
            (facts[:said] || "")
        )

        {:error, {:throttled, seconds}}
    end
  end

  defp transport_failed(call, reason, waited_ms) do
    facts = %{attempt: call.attempt, waited: waited_ms}

    if call.attempt < max_attempts() do
      Traffic.retry()
      wait_ms = retry_wait_ms(call.attempt)

      note =
        "transport error #{inspect(reason)}, retrying in #{wait_ms} ms " <>
          "(attempt #{call.attempt + 1} of #{max_attempts()})"

      log_call(:warn, call, facts, note)

      Process.sleep(wait_ms)
      request(call.method, call.url, call.options, call.attempt + 1)
    else
      Traffic.failed(:transport)
      log_call(:error, call, facts, "transport error #{inspect(reason)}")
      {:error, {:transport, reason}}
    end
  end

  # `GET /wiki/rest/api/content?limit=50&spaceKey=ENG&type=page 200 42 ms`
  defp log_call(level, call, facts, note) do
    line =
      [
        call_label(call),
        facts[:status],
        facts[:ms] && "#{facts[:ms]} ms",
        attempt_note(facts[:attempt]),
        note
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    # Only the facts the line cannot carry: the attempt a retried call is on, and
    # the wait the limiter imposed.
    details =
      %{
        kind: :http,
        method: call.method,
        url: path_of(call.url),
        status: facts[:status],
        ms: facts[:ms],
        bytes: facts[:bytes]
      }
      |> maybe_fact(:attempt, facts[:attempt] > 1 && facts[:attempt])
      |> maybe_fact(:waited, facts[:waited] > 0 && facts[:waited])

    Log.add(level, line, details)
  end

  defp maybe_fact(details, _key, false), do: details
  defp maybe_fact(details, _key, nil), do: details
  defp maybe_fact(details, key, value), do: Map.put(details, key, value)

  defp attempt_note(attempt) when attempt > 1, do: "(#{attempt}/#{max_attempts()})"
  defp attempt_note(_attempt), do: nil

  defp call_label(call),
    do: "#{call.method |> to_string() |> String.upcase()} #{path_of(call.url)}"

  defp path_of(url) do
    uri = URI.parse(url)

    # `expand` is the same column list on every call and says nothing about
    # which content was asked for, so it is left out of the line.
    query =
      if uri.query, do: uri.query |> URI.decode_query() |> Map.delete("expand"), else: %{}

    path = (uri.path || "/") <> if(query == %{}, do: "", else: "?" <> readable(query))

    # A download that leaves the site (the media API) means nothing without its
    # host, so the host is shown only when it is not the configured one.
    label = if uri.host == site_host(), do: path, else: "#{uri.host}#{path}"

    if String.length(label) > 160, do: String.slice(label, 0, 159) <> "…", else: label
  end

  # A CQL query is the one thing on the line an operator wants to read, so the
  # values are shown as written instead of percent-encoded.
  defp readable(query) do
    query
    |> Enum.sort()
    |> Enum.map_join("&", fn {key, value} -> "#{key}=#{value}" end)
  end

  defp site_host do
    (config()[:base_url] || "") |> URI.parse() |> Map.get(:host)
  end

  defp body_size(%Req.Response{body: body}) when is_binary(body), do: byte_size(body)
  defp body_size(_response), do: 0

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp check_size(%Req.Response{body: body} = response) when is_binary(body) do
    limit =
      if String.contains?(
           response.headers["content-type"] |> List.wrap() |> List.first() || "",
           "json"
         ) do
        config()[:max_json_bytes] || 10_000_000
      else
        config()[:max_attachment_bytes] || 100_000_000
      end

    if byte_size(body) > limit,
      do: {:error, {:body_too_large, byte_size(body), limit}},
      else: {:ok, response}
  end

  defp check_size(response), do: {:ok, response}

  defp retryable?(%Req.Response{status: status}), do: status == 429 or status >= 500

  defp level_for(status) when status in 200..399, do: :debug
  defp level_for(404), do: :debug
  defp level_for(401), do: :error
  defp level_for(403), do: :error
  defp level_for(status) when status >= 500, do: :error
  defp level_for(_status), do: :warn

  defp retry_wait_ms(attempt), do: retry_backoff_ms() * Integer.pow(2, attempt - 1)

  # Confluence answers a throttle with `Retry-After` in seconds and asks that it
  # be obeyed. Our own backoff (250 ms, 500 ms, 1 s) falls inside the same
  # throttle window, so ignoring the header spends the retry budget and fails a
  # page that a pause would have saved.
  #
  # A wait longer than `@max_retry_after_ms` is a different animal: it is the
  # token's whole budget, hours sometimes, and obeying it inside a request holds
  # the sync still for that long — no page progress, no error, nothing for an
  # operator to see. That wait belongs to the run, which reschedules itself,
  # not to a call that has nowhere to put the time.
  defp retry_plan(attempt, ask) do
    case ask do
      # The site named a number, and it is longer than a request may sit still.
      {:ok, asked_ms, _header} when asked_ms > @max_retry_after_ms ->
        {:throttled, div(asked_ms, 1000)}

      {:ok, asked_ms, _header} ->
        {:wait, max(retry_wait_ms(attempt), asked_ms)}

      :none ->
        {:wait, retry_wait_ms(attempt)}
    end
  end

  # Only a throttle is answered with a number; a `5xx` is the site's own trouble
  # and says nothing about when it will be over.
  defp throttle_note(429, ask), do: RetryAfter.note(ask)
  defp throttle_note(_status, _ask), do: ""

  defp decode_json(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp body_snippet(body) when is_binary(body), do: String.slice(body, 0, 200)
  defp body_snippet(_), do: ""

  # A refusal is only useful on the line if the line also says what the site
  # said: the code sends the operator to another tab to learn the reason, and
  # Confluence's own words ("Please contact your administrator") are the only
  # thing that names it. One line, whitespace collapsed, short enough to read.
  defp said(body) when is_binary(body) do
    case body |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 160) do
      "" -> nil
      text -> "— " <> text
    end
  end

  defp said(%Req.Response{status: status, body: body})
       when status >= 400 and status != 404,
       do: said(body)

  defp said(_response), do: nil

  defp auth_headers do
    config = config()

    cond do
      is_binary(config[:email]) and is_binary(config[:api_token]) ->
        [{"authorization", "Basic " <> Base.encode64("#{config[:email]}:#{config[:api_token]}")}]

      is_binary(config[:api_token]) ->
        [{"authorization", "Bearer " <> config[:api_token]}]

      true ->
        []
    end
  end

  # The credential belongs to the configured site and to nothing else.
  #
  # A download can be redirected to another host — an attachment to the media
  # CDN, a profile picture to Gravatar — and those redirects are followed. The
  # header is attached only when the request goes to the site's own host, so a
  # third party never receives a token that can read the whole site.
  defp credential_for(url) do
    site = config()[:base_url] |> URI.parse() |> Map.get(:host)

    if URI.parse(url) |> Map.get(:host) == site, do: auth_headers(), else: []
  end

  defp api_base do
    base = (config()[:base_url] || "") |> String.trim_trailing("/")

    cond do
      String.ends_with?(base, "/rest/api") -> base
      String.ends_with?(base, "/wiki") -> base <> "/rest/api"
      base == "" -> "/rest/api"
      true -> base <> "/wiki/rest/api"
    end
  end

  defp format_cql_time(%DateTime{} = time) do
    time |> DateTime.truncate(:second) |> Calendar.strftime("%Y-%m-%d %H:%M")
  end

  # The site this client reads, as an address. One accessor, so a parse never
  # reaches for another module's configuration — see `WebAddress`.
  defp base_url, do: config()[:base_url]

  # The workspace's settings, or the ones `probe/1` is asking about: those live
  # in the calling process for the length of that call.
  defp config do
    Process.get(
      {__MODULE__, :config},
      Application.get_env(:confluence_phx_mirror, __MODULE__, [])
    )
  end
end
