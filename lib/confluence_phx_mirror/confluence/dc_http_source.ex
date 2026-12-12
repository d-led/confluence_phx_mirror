defmodule ConfluencePhxMirror.Confluence.DcHttpSource do
  @moduledoc """
  Reads content from a Confluence **Data Center** site over its REST API.

  This is a separate client on purpose, not a mode of `HttpSource`. A Data
  Center install differs in things a shared implementation would have to guess
  at, and a guess is what breaks the other edition:

    * **where the REST root is.** Cloud serves its wiki under `/wiki`; a DC
      install is served from whatever context path it was deployed at — the
      root, or `/confluence`. Here the base URL *is* the install's URL and
      `/rest/api` is appended to it. Nothing is inferred from the host name.
    * **how credentials are sent.** DC's production door is a personal access
      token (bearer). Basic is only used when a username *and* password are
      configured, because DC 10 blocks Basic by default.
    * **how a list pages.** DC answers `start`/`limit` and its `_links.next` is
      an absolute URL built from the server's own base URL, which behind a
      reverse proxy can point somewhere this process cannot reach. Paging is
      therefore done with offsets when the site allows it.
    * **how people and groups are named.** DC has `username`/`userKey` (no
      `accountId`), publishes groups without ids, and still serves
      `/group/{name}/member`, the route Cloud removed.

  The parsing of *content* is shared with `HttpSource` (`parse_page/2`,
  `parse_comment/2`, `parse_restrictions/1`, …): a page is a page on both
  editions, and the mirror's ingestion must not fork with the client.

  Configuration (`config :confluence_phx_mirror, DcHttpSource`, or environment):

    * `:base_url` – the install's URL, e.g. `http://localhost:8090` or
      `https://wiki.example.com/confluence` (`CM_CONFLUENCE_SITE`)
    * `:api_token` – a personal access token, sent as `Authorization: Bearer`
      (`CM_DC_TOKEN` — not `CM_ATL_TOKEN`, which is a Cloud credential)
    * `:cookie` – a session cookie, for an install reached through a browser
      session; it expires with that session (`CM_DC_COOKIE`). Either the
      `JSESSIONID=…` pair or the bare value a browser's cookie table shows is
      accepted, because pasting the value is what a person does
    * `:username` + `:password` – optional Basic credentials, for an instance
      that has Basic enabled and no token (`CM_DC_USERNAME`, `CM_DC_PASSWORD`)
    * `:spaces`, `:page_size`, `:requests_per_second`, `:burst`, `:retries` as
      for the Cloud client (`CM_SPACES`, `CM_HTTP_PAGE_SIZE`, …)
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.{
    HttpSource,
    RateLimiter,
    RetryAfter,
    SafeURL,
    Traffic,
    WebAddress
  }

  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync.Log
  alias ConfluencePhxMirror.Sync.SpaceScope

  @page_expand "body.storage,body.export_view,version,ancestors,metadata.labels,space,history"
  @anonymous_expand "body.anonymous_export_view"
  @comment_expand "body.storage,body.export_view,version,history"
  @page_types ["page", "blogpost"]
  @max_retry_after_ms 60_000

  defp page_limit, do: Settings.confluence_page_size()
  defp max_attempts, do: config()[:retries] || 3
  defp retry_backoff_ms, do: config()[:retry_backoff_ms] || 250

  # A `429` is not a slow server: the site is telling the client to stop, and a
  # client that comes back in a quarter of a second is asking the same question
  # again. So a throttle waits in seconds rather than milliseconds, is tried more
  # times than a `5xx`, and is never waited out for longer than one request may
  # sit still — past that the run is told, and it comes back later.
  defp throttle_attempts, do: config()[:throttle_retries] || max(max_attempts(), 5)
  defp throttle_backoff_ms, do: config()[:throttle_backoff_ms] || max(retry_backoff_ms(), 2_000)

  # ---------------------------------------------------------------------------
  # Source behaviour
  # ---------------------------------------------------------------------------

  @impl true
  def name, do: "confluence-dc-http"

  @impl true
  def kind, do: :live

  @impl true
  def web_url, do: WebAddress.web_url(base_url())

  @doc """
  Who the install says this client is — the one call that answers "does this
  connection work, and as whom?" without reading any content.

  DC answers `/rest/api/user/current` with the account's own name and address, so
  a `401` here means the credential in force was not accepted at all: an expired
  `JSESSIONID`, or a token this install does not take. Which one it was is what
  `credential_door/0` names, and what the sync log's refusal line reports.
  """
  @spec probe() :: {:ok, map()} | {:error, term()}
  def probe do
    with {:ok, url} <- build_url("/user/current", %{}),
         {:ok, body} <- request_json("/user/current", %{}) do
      {:ok,
       %{
         base_url: base_url(),
         url: url,
         display_name: body["displayName"] || body["username"],
         email: body["email"],
         account_id: body["userKey"] || body["accountId"],
         door: credential_door()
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
  def probe(settings) when is_list(settings) do
    key = {__MODULE__, :config}
    previous = Process.get(key)

    Process.put(
      key,
      Keyword.merge(Application.get_env(:confluence_phx_mirror, __MODULE__, []), settings)
    )

    try do
      probe()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @doc """
  What this client signs a request with, in words — "a session cookie", "a
  personal access token", "a username and password", "no credential at all".

  A window and a log line say it, because a `401` from a token the site ignores
  and a `401` from a session that expired read exactly alike.
  """
  @spec credential_door() :: String.t()
  def credential_door do
    case credential() do
      {:bearer, _token} -> "a personal access token"
      {:cookie, _header} -> "a session cookie"
      {:basic, _encoded} -> "a username and password"
      :none -> "no credential at all"
    end
  end

  @impl true
  def spaces(_opts) do
    with {:ok, results} <-
           paginate_json("/space", %{
             "limit" => page_limit(),
             "expand" => "description.plain,homepage,icon,metadata.labels"
           }) do
      {:ok, Enum.map(results, &HttpSource.parse_space(&1, base_url()))}
    end
  end

  # DC filters on one `type` at a time as well, so the two listings stay two.
  @impl true
  def pages(space_key, opts) do
    with {:ok, pages} <- paginate_json("/content", content_params(space_key, "page", opts)),
         {:ok, posts} <- paginate_json("/content", content_params(space_key, "blogpost", opts)) do
      {:ok, Enum.map(pages ++ posts, &HttpSource.parse_page(&1, space_key, base_url()))}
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

  defp page_expand(opts) do
    if Keyword.get(opts, :anonymous_body?, false),
      do: @page_expand <> "," <> @anonymous_expand,
      else: @page_expand
  end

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

    with {:ok, body} <- request_json(path, %{"expand" => page_expand(anonymous_body?: true)}) do
      {:ok, HttpSource.parse_page(body, space_key_of(body), base_url())}
    end
  end

  @impl true
  def comments(confluence_id, _opts) do
    path = "/content/#{confluence_id}/child/comment"

    with {:ok, results} <- paginate_json(path, %{"limit" => 100, "expand" => @comment_expand}),
         comments = Enum.map(results, &HttpSource.parse_comment(&1, confluence_id, base_url())),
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
      {:ok, HttpSource.parse_restrictions(body)}
    end
  end

  @impl true
  def attachment_data(attachment, _opts) do
    with {:ok, url} <- download_url(attachment.download_url) do
      fetch_bytes(url, & &1.body)
    end
  end

  @impl true
  def space_icon(%{path: path}, _opts) when is_binary(path) do
    with {:ok, url} <- download_url(path) do
      fetch_bytes(url, fn response ->
        %{body: response.body, media_type: media_type(response)}
      end)
    end
  end

  # DC answers the *same* grant records on the space itself (`?expand=permissions`)
  # and on `/space/{key}/permissions`. Both are flat: one row per operation and
  # subject, where the subject carries `name` for a group, `userKey`/`username`
  # for a person, and nothing for anonymous access.
  @impl true
  def space_permissions(space_key, _opts) when is_binary(space_key) and space_key != "" do
    path = "/space/#{URI.encode_www_form(space_key)}"

    case request_json(path, %{"expand" => "permissions"}) do
      {:ok, body} ->
        {:ok, parse_space_permissions(body)}

      {:error, :not_found} ->
        # An older build may not expand permissions on the space; the explicit
        # resource is the documented route, and answers with the same records.
        with {:ok, rows} <- request_json("#{path}/permissions", %{}) do
          {:ok, parse_space_permissions(rows)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The `read` grants in a Data Center permissions answer.

  Two envelopes carry them: the space record's `permissions: {data: [...]}` and
  the bare array from `/space/{key}/permissions`. A subject is a group name, a
  person's `userKey`/`username`, or anonymous.
  """
  def parse_space_permissions(%{"permissions" => %{"data" => rows}})
      when is_list(rows),
      do: rows |> Enum.flat_map(&read_grant/1) |> Enum.uniq()

  def parse_space_permissions(rows) when is_list(rows),
    do: rows |> Enum.flat_map(&read_grant/1) |> Enum.uniq()

  def parse_space_permissions(_no_permissions), do: []

  defp read_grant(%{"operation" => %{"operationKey" => "read"}} = row),
    do: grant_subjects(row["subject"])

  defp read_grant(_other_operation), do: []

  defp grant_subjects(%{"type" => "group", "name" => name}) when is_binary(name) do
    case non_blank(name) do
      nil -> []
      group -> [subject("group", String.downcase(group))]
    end
  end

  defp grant_subjects(%{"type" => "user"} = row) do
    [row["userKey"], row["username"]]
    |> Enum.map(&non_blank/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&subject("user", &1))
  end

  defp grant_subjects(%{"type" => "anonymous"}), do: [subject("anonymous", nil)]
  defp grant_subjects(_unknown), do: []

  defp subject(type, key), do: %{operation: "read", subject_type: type, subject_key: key}

  # A subject a grant cannot be about is no grant at all: a blank name stored as
  # a permission row would narrow the space to nobody instead of to somebody.
  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      present -> present
    end
  end

  defp non_blank(_absent), do: nil

  # DC lists groups with a name and no id, and still serves the name-addressed
  # member route that Cloud removed — so the name is what membership is keyed by.
  @impl true
  def groups(_opts) do
    with {:ok, results} <- paginate_json("/group", %{"limit" => page_limit()}) do
      {:ok, Enum.map(results, &%{name: &1["name"], id: &1["id"]})}
    end
  end

  @impl true
  def each_group_member_page(%{name: name}, _opts, sink) when is_binary(name) do
    path = "/group/#{URI.encode_www_form(name)}/member"
    page_members(path, %{"limit" => page_limit()}, sink, 0)
  end

  def each_group_member_page(%{name: name}, _opts, _sink), do: {:error, {:no_group_name, name}}

  # A group whose id *is* published can be read that way too; DC builds without
  # ids simply never take this clause.
  def each_group_member_page(%{id: id}, _opts, sink) when is_binary(id) do
    page_members("/group/#{URI.encode_www_form(id)}/member", %{"limit" => page_limit()}, sink, 0)
  end

  defp page_members(path, params, sink, count) do
    with {:ok, body} <- request_json(path, params) do
      members =
        body |> Map.get("results", []) |> Enum.map(&parse_member/1) |> Enum.reject(&is_nil/1)

      Enum.each(members, &sink.([&1]))

      case get_in(body, ["_links", "next"]) do
        next when is_binary(next) ->
          page_members(next, %{}, sink, count + length(members))

        _last_page ->
          {:ok, count + length(members)}
      end
    end
  end

  # DC says `username` and `userKey`; the e-mail is present for an admin caller.
  defp parse_member(member) do
    %{
      account_id: member["userKey"] || member["accountId"],
      email: blank(member["email"]),
      display_name: member["displayName"]
    }
  end

  defp blank(""), do: nil
  defp blank(value), do: value

  @impl true
  def groups_of_account(account_id, _opts) when is_binary(account_id) and account_id != "" do
    params = %{"username" => account_id, "limit" => page_limit()}

    with {:ok, results} <- paginate_json("/user/memberof", params) do
      {:ok, results |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1)}
    end
  end

  @impl true
  def user_status(account_id, _opts) when is_binary(account_id) and account_id != "" do
    with {:ok, body} <-
           request_json("/user", %{"username" => account_id, "expand" => "status"}) do
      {:ok,
       %{
         account_status: body["status"],
         email: body["email"],
         display_name: body["displayName"]
       }}
    end
  end

  @impl true
  def person(account_id, _opts) when is_binary(account_id) and account_id != "" do
    with {:ok, body} <- request_json("/user", %{"username" => account_id}) do
      {:ok, %{display_name: body["displayName"], avatar: picture(body)}}
    end
  end

  # DC publishes the picture's own path (`/images/icons/profilepics/default.svg`
  # or an uploaded file); there is no account-id avatar route to build.
  defp picture(body) do
    case get_in(body, ["profilePicture", "path"]) do
      path when is_binary(path) and path != "" ->
        with {:ok, url} <- download_url(path),
             {:ok, image} <-
               fetch_bytes(url, fn r -> %{body: r.body, media_type: media_type(r)} end) do
          image
        else
          _unavailable -> nil
        end

      _none ->
        nil
    end
  end

  @impl true
  def changed_since(since, opts) do
    cql = ~s[lastmodified >= "#{format_cql_time(since)}" and type in (page, blogpost)]
    params = %{"cql" => cql, "limit" => page_limit(), "expand" => page_expand(opts)}

    with {:ok, results} <- paginate_json("/content/search", params) do
      allowed = SpaceScope.wanted()

      pages =
        results
        |> Enum.map(&HttpSource.parse_page(&1, space_key_of(&1), base_url()))
        |> Enum.filter(&SpaceScope.import?(allowed, &1.space_key))

      {:ok, pages}
    end
  end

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

  defp comment_owners(results) do
    for %{"type" => "comment", "id" => id, "container" => %{"type" => type, "id" => page}} <-
          results,
        type in @page_types,
        into: %{},
        do: {to_string(id), parse_id(page)}
  end

  defp touched_cql(nil), do: "type in (comment, attachment)"

  defp touched_cql(since) do
    ~s[lastmodified >= "#{format_cql_time(since)}" and type in (comment, attachment)]
  end

  defp resolve_owners([], acc),
    do: {:ok, %{acc | pages: acc.pages |> Enum.reverse() |> Enum.uniq()}}

  defp resolve_owners([result | rest], acc) do
    case owner_step(result, acc) do
      {:ok, acc} -> resolve_owners(rest, acc)
      error -> error
    end
  end

  # What one changed thing contributes: the page it belongs to, the space it
  # hangs in, or the page the comment it belongs to sits under.
  defp owner_step(result, acc) do
    case HttpSource.owner_of(result) do
      {:page, page_id} -> {:ok, add_page(acc, page_id)}
      :space -> {:ok, %{acc | space_attachments: acc.space_attachments + 1}}
      {:comment, comment_id} -> comment_owner_step(acc, comment_id)
      {:unexpected, type} -> {:error, {:unexpected_container, type}}
      :no_container -> {:error, :no_container}
    end
  end

  defp comment_owner_step(acc, comment_id) do
    case Map.fetch(acc.comments, to_string(comment_id)) do
      {:ok, page_id} -> {:ok, add_page(acc, page_id)}
      :error -> resolve_comment_owner(acc, comment_id)
    end
  end

  defp add_page(acc, page_id), do: %{acc | pages: [page_id | acc.pages]}

  # A comment outside the page it was read with is asked for by itself, once.
  defp resolve_comment_owner(acc, comment_id) do
    case request_json("/content/#{comment_id}", %{"expand" => "container"}) do
      {:ok, %{"container" => %{"type" => type, "id" => id}}} when type in @page_types ->
        {:ok, add_page(acc, parse_id(id))}

      {:ok, body} ->
        {:error, {:comment_container, body["container"]}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp comment_attachments([], _page_id), do: {:ok, %{}}

  defp comment_attachments(comments, page_id) do
    ids = Enum.map_join(comments, ", ", & &1.id)

    params = %{
      "cql" => "container in (#{ids}) and type = attachment",
      "limit" => page_limit(),
      "expand" => "container,version"
    }

    with {:ok, results} <- paginate_json("/content/search", params) do
      {:ok, HttpSource.group_comment_files(results, page_id)}
    end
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
        Path.basename(content["_expandable"]["space"])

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
  # URLs
  # ---------------------------------------------------------------------------

  # The install's own URL plus `/rest/api`. `base_url` is configured whole —
  # `http://host:8090` or `https://host/confluence` — so a context path is the
  # operator's statement, not a guess made here.
  defp api_base do
    base = (config()[:base_url] || "") |> String.trim_trailing("/")

    cond do
      String.ends_with?(base, "/rest/api") -> base
      base == "" -> "/rest/api"
      true -> base <> "/rest/api"
    end
  end

  defp build_url(path, params) do
    path = String.replace_prefix(path, "/rest/api", "")

    url =
      if String.starts_with?(path, ["http://", "https://"]),
        do: path,
        else: api_base() <> path

    url = if params == %{}, do: url, else: url <> "?" <> URI.encode_query(params)
    SafeURL.resolve(url, config()[:base_url])
  end

  # Web links DC publishes are paths below the install root (`/display/KEY`,
  # `/spaces/KEY/overview`), so they are resolved against `base_url` itself.
  defp download_url(path) when is_binary(path) do
    if String.starts_with?(path, "/rest/api"),
      do: build_url(path, %{}),
      else: SafeURL.resolve(path, config()[:base_url])
  end

  # ---------------------------------------------------------------------------
  # HTTP
  # ---------------------------------------------------------------------------

  defp paginate_json(path, params), do: paginate(path, params, [])

  # Chunks are kept whole and joined once at the end: `acc ++ results` per page
  # copies every result collected so far, which is quadratic in the number of
  # chunks (see `HttpSource`).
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

  defp request_json(path, params) do
    with {:ok, url} <- build_url(path, params) do
      attempt(url, 1)
    end
  end

  # One call, one line in the sync log, one tick in `Traffic` — the same account
  # the Cloud client keeps.
  defp attempt(url, attempt) do
    case send_get(url) do
      {{:ok, %Req.Response{} = response}, elapsed, waited_ms} ->
        settle(response, url, attempt, elapsed, waited_ms)

      # `max_attempts/0` reads configuration, so it cannot sit in a guard.
      {{:error, reason}, _elapsed, _waited} ->
        if attempt < max_attempts() do
          Process.sleep(retry_backoff_ms() * Integer.pow(2, attempt - 1))
          attempt(url, attempt + 1)
        else
          Traffic.failed(:transport)

          Log.add(:error, "GET #{url} transport error #{inspect(reason)}", %{
            kind: :http,
            url: url
          })

          {:error, {:transport, reason}}
        end
    end
  end

  # Every request this client makes goes through here, attachments included: a
  # page with fifteen images sends fifteen requests, and they are as much a part
  # of the pace as the page read that found them.
  defp send_get(url) do
    {:ok, waited_ms} = RateLimiter.acquire()
    Traffic.throttled(waited_ms)

    started = System.monotonic_time(:millisecond)

    response =
      Req.request(
        [
          method: :get,
          url: url,
          headers: credential_for(url),
          receive_timeout: config()[:request_timeout_ms] || 30_000,
          connect_options: [timeout: config()[:connect_timeout_ms] || 10_000],
          redirect: false,
          retry: false,
          decode_body: false
        ] ++ (config()[:req_options] || [])
      )

    {response, System.monotonic_time(:millisecond) - started, waited_ms}
  end

  defp settle(%Req.Response{status: status} = response, url, attempt, elapsed, waited_ms) do
    Traffic.request(status, elapsed, body_bytes(response.body))
    status_answer(status, response, url, attempt, elapsed, waited_ms)
  end

  defp body_bytes(body) when is_binary(body), do: byte_size(body)
  defp body_bytes(_body), do: 0

  # What a status means, one family per clause; each family's own conditions
  # live in the function named beside it.
  defp status_answer(status, response, url, _attempt, elapsed, waited_ms)
       when status in 200..299,
       do: answered(response, url, status, elapsed, waited_ms)

  defp status_answer(429, response, url, attempt, _elapsed, _waited_ms),
    do: throttle(url, response, attempt, &attempt(url, &1))

  defp status_answer(status, response, url, attempt, elapsed, _waited_ms)
       when status >= 500,
       do: server_error(response, url, status, attempt, elapsed)

  defp status_answer(401, response, url, _attempt, elapsed, _waited_ms) do
    Traffic.failed(401)
    refused(url, 401, elapsed, response.body)
    {:error, {:unauthorized, body_snippet(response.body)}}
  end

  defp status_answer(403, response, url, _attempt, elapsed, _waited_ms) do
    Traffic.failed(403)
    refused(url, 403, elapsed, response.body)
    {:error, {:forbidden, body_snippet(response.body)}}
  end

  defp status_answer(404, _response, url, _attempt, _elapsed, _waited_ms) do
    Log.add(:debug, "GET #{url} 404", %{kind: :http, url: url, status: 404})
    {:error, :not_found}
  end

  defp status_answer(status, response, url, _attempt, elapsed, _waited_ms) do
    failed_response(response, url, status, elapsed)
  end

  defp failed_response(response, url, status, elapsed) do
    Traffic.failed(status)
    refused(url, status, elapsed, response.body)
    {:error, {:http, status, body_snippet(response.body)}}
  end

  defp answered(response, url, status, elapsed, waited_ms) do
    waited = if waited_ms > 0, do: " (waited #{waited_ms} ms)", else: ""

    Log.add(:debug, "GET #{url} #{status} #{elapsed} ms#{waited}", %{
      kind: :http,
      url: url,
      status: status
    })

    decode_json(response.body)
  end

  defp retrying(response, url, status, attempt, elapsed) do
    Traffic.retry()

    Log.add(
      :warn,
      "GET #{url} #{status} #{elapsed} ms#{said(response.body)}: retrying",
      %{kind: :http, url: url, status: status}
    )

    stopped_or(backoff(attempt), fn -> attempt(url, attempt + 1) end)
  end

  # `max_attempts/0` reads configuration, which a guard cannot; the last
  # attempt is the failure the caller acts on — with the site's words, as every
  # other unhandled status answers.
  defp server_error(response, url, status, attempt, elapsed) do
    if attempt < max_attempts() do
      retrying(response, url, status, attempt, elapsed)
    else
      failed_response(response, url, status, elapsed)
    end
  end

  # A wait before the next attempt, unless the mirror was set to stop reading:
  # a pause that only applies to the *next* run is a pause a request sleeping
  # through a minute of backoff never notices, which is what an operator sees as
  # "pause did nothing".
  defp stopped_or(wait_ms, again) do
    if Settings.sync_paused?() do
      {:error, {:paused, Settings.paused_sentence()}}
    else
      Process.sleep(wait_ms)
      again.()
    end
  end

  # A refusal is only useful on the line if the line also says what the site
  # said: the code sends the operator to another tab to learn the reason, and
  # Confluence's own words are the only thing that names it.
  defp refused(url, status, elapsed, body) do
    Log.add(
      if(status >= 500, do: :error, else: :warn),
      "GET #{url} #{status} #{elapsed} ms#{said(body)}; signed in with #{door()}",
      %{kind: :http, url: url, status: status}
    )
  end

  defp said(body) when is_binary(body) do
    case body |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 160) do
      "" -> nil
      text -> " — " <> text
    end
  end

  defp said(_body), do: nil

  # How long this call waits before trying again — and, for a throttle, who
  # waits. Every wait is jittered: workers that were refused together sleep the
  # same number of milliseconds and come back together, which is the burst that
  # was refused in the first place.
  defp backoff(attempt) do
    jitter(retry_backoff_ms() * Integer.pow(2, attempt - 1))
  end

  # One `429`, answered once so that both request paths answer it the same way.
  # `again` is how this path retries with a later attempt number.
  defp throttle(url, response, attempt, again) do
    ask = RetryAfter.wait(response.headers)

    case throttle_plan(attempt, ask) do
      {:wait, wait_ms} ->
        Traffic.retry()
        # The refusal was addressed to the client, not to this call: the workers
        # that have not been refused yet wait too, rather than spending the same
        # refusal one by one.
        RateLimiter.pause(wait_ms)

        Log.add(
          :warn,
          "GET #{url} 429#{RetryAfter.note(ask)}: the client waits #{wait_ms} ms and asks again",
          %{kind: :http, url: url, status: 429}
        )

        stopped_or(wait_ms, fn -> again.(attempt + 1) end)

      {:come_back, seconds} ->
        # Longer than a request may sit still: sleeping through it is what turned
        # a throttle into a run that read nothing for an hour. The run is told
        # the number, ends as paused, and the schedule brings it back.
        Traffic.failed(:throttled)
        RateLimiter.pause(seconds * 1000)

        Log.add(
          :warn,
          "GET #{url} 429#{RetryAfter.note(ask)}: the site is throttling the client; " <>
            "this run stops and comes back in #{seconds}s",
          %{kind: :http, url: url, status: 429}
        )

        {:error, {:throttled, seconds}}
    end
  end

  defp throttle_plan(attempt, ask) do
    asked_ms = named_wait(ask)
    wait_ms = max(throttle_backoff_ms() * Integer.pow(2, attempt - 1), asked_ms)

    cond do
      # The site named a number, and it is more than a request may wait.
      asked_ms > @max_retry_after_ms -> {:come_back, div(asked_ms, 1000)}
      attempt >= throttle_attempts() -> {:come_back, div(wait_ms, 1000)}
      true -> {:wait, jitter(wait_ms)}
    end
  end

  defp named_wait({:ok, wait_ms, _header}), do: wait_ms
  defp named_wait(:none), do: 0

  defp jitter(wait_ms) when wait_ms <= 0, do: 0
  defp jitter(wait_ms), do: wait_ms + :rand.uniform(div(wait_ms, 4) + 1) - 1

  # An attachment is walked one redirect at a time and answered like any other
  # call: paced, counted, retried when the site is throttling. The answer's
  # shape picks the family; each family's own conditions live beside it.
  defp fetch_bytes(url, shape, attempt \\ 1) do
    {response, elapsed, _waited} = send_get(url)
    answer(response, elapsed, url, shape, attempt)
  end

  defp answer({:error, reason}, _elapsed, _url, _shape, _attempt) do
    Traffic.failed(:transport)
    {:error, {:transport, reason}}
  end

  defp answer({:ok, %Req.Response{status: status} = response}, elapsed, _url, shape, _attempt)
       when status in 200..299 do
    Traffic.request(status, elapsed, byte_size(response.body))
    {:ok, shape.(response)}
  end

  defp answer({:ok, %Req.Response{status: status} = response}, elapsed, url, shape, attempt)
       when status in [301, 302, 303, 307, 308],
       do: follow_redirect(response, elapsed, url, shape, attempt)

  defp answer({:ok, %Req.Response{status: 429} = response}, elapsed, url, shape, attempt) do
    Traffic.request(429, elapsed, 0)
    throttle(url, response, attempt, &fetch_bytes(url, shape, &1))
  end

  defp answer({:ok, %Req.Response{status: status} = response}, elapsed, url, shape, attempt)
       when status >= 500,
       do: retry_download(response, elapsed, url, shape, attempt)

  defp answer({:ok, %Req.Response{status: status}}, elapsed, _url, _shape, _attempt) do
    Traffic.request(status, elapsed, 0)
    Traffic.failed(status)
    {:error, {:http, status}}
  end

  # A redirect is followed only to a host this client may download from, and
  # only four times: an address that never settles is a loop, not a walk.
  defp follow_redirect(response, elapsed, _url, _shape, attempt) when attempt >= 4 do
    Traffic.request(response.status, elapsed, 0)
    Traffic.failed(response.status)
    {:error, {:http, response.status}}
  end

  defp follow_redirect(response, elapsed, url, shape, attempt) do
    Traffic.request(response.status, elapsed, 0)

    location = List.wrap(response.headers["location"]) |> List.first()

    with true <- is_binary(location),
         target = url |> URI.merge(location) |> URI.to_string(),
         true <- download_host?(target) do
      fetch_bytes(target, shape, attempt + 1)
    else
      _ -> {:error, {:redirect_not_allowed, location}}
    end
  end

  defp retry_download(response, elapsed, url, shape, attempt) do
    Traffic.request(response.status, elapsed, 0)

    if attempt < max_attempts() do
      Traffic.retry()
      Process.sleep(backoff(attempt))
      fetch_bytes(url, shape, attempt + 1)
    else
      Traffic.failed(response.status)
      {:error, {:http, response.status}}
    end
  end

  defp download_host?(url) do
    host = url |> URI.parse() |> Map.get(:host) || ""
    site = config()[:base_url] |> URI.parse() |> Map.get(:host)
    host == site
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

  defp decode_json(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp decode_json(_empty), do: {:ok, %{}}

  defp body_snippet(body) when is_binary(body), do: String.slice(body, 0, 200)
  defp body_snippet(_), do: ""

  # A personal access token is the production door on DC; Basic is only used when
  # an operator configured a username and password (and the instance allows it).
  # A session cookie is the third door — the one a browser already walked
  # through — and it is the only credential here with a clock on it: a
  # `JSESSIONID` stops working when the session it belongs to does, so it is
  # sent only when nothing better was configured.
  defp credential_for(url) do
    site = config()[:base_url] |> URI.parse() |> Map.get(:host)

    if URI.parse(url) |> Map.get(:host) == site, do: auth_headers(), else: []
  end

  defp auth_headers do
    case credential() do
      {:bearer, token} -> [{"authorization", "Bearer " <> token}]
      {:cookie, header} -> [{"cookie", header}]
      {:basic, encoded} -> [{"authorization", "Basic " <> encoded}]
      :none -> []
    end
  end

  # What this client signs a request with — the three doors, in the order that
  # survives longest: a token outlives a password, and a password outlives the
  # browser session a cookie belongs to.
  defp credential do
    config = config()

    cond do
      present?(config[:api_token]) ->
        {:bearer, config[:api_token]}

      present?(config[:cookie]) ->
        {:cookie, cookie_header(config[:cookie])}

      is_binary(config[:username]) and is_binary(config[:password]) ->
        {:basic, Base.encode64("#{config[:username]}:#{config[:password]}")}

      true ->
        :none
    end
  end

  # An operator pastes what their browser shows them, and a browser's cookie
  # table shows a session's *value*. Confluence answers `Cookie: <value>` with
  # "Client must be authenticated to access this resource" — no cookie was
  # named, so no session was found — so a paste that names no cookie is given
  # the name DC gives it. A whole `Cookie:` line copied out of a request is read
  # too, because that is the other shape a person has in front of them.
  defp cookie_header(pasted) do
    cookie =
      pasted
      |> String.replace(~r/\r?\n/, " ")
      |> String.trim()
      |> String.replace(~r/^cookie:\s*/i, "")
      |> String.trim()

    if Regex.match?(~r/^[A-Za-z0-9_.\-]+=/, cookie), do: cookie, else: "JSESSIONID=" <> cookie
  end

  # What the refusal says the client signed in with, so an expired session and a
  # token the site ignores do not read alike in the log.
  defp door, do: credential_door()

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp format_cql_time(%DateTime{} = time) do
    time |> DateTime.truncate(:second) |> Calendar.strftime("%Y-%m-%d %H:%M")
  end

  # The install this client reads, as an address — the one its own parse calls
  # hand to the shared parser, so a record's address is the install's.
  defp base_url, do: config()[:base_url]

  # The settings for this call, or the workspace's: `probe/1` hands a connection
  # that is not saved yet to the calling process for the length of that call.
  defp config do
    Process.get(
      {__MODULE__, :config},
      Application.get_env(:confluence_phx_mirror, __MODULE__, [])
    )
  end
end
