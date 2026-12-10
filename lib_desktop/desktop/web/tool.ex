defmodule ConfluencePhxMirror.Desktop.Web.Tool do
  @moduledoc """
  The tool's own screens, under `/__tool`: the connection, and the mirror run it
  queues.

  Everything a reader looks at is the mirror's own — the same LiveViews, the
  same admin area, at the same paths — and it is served by the endpoint mounted
  beside this router (see `ConfluencePhxMirror.Desktop.Web.Dispatch`). What is
  left here is what a single-user tool has and a deployment does not: where its
  site is and which token reaches it, and the one press that starts or stops the
  mirror touching its own catalogue.

  Starting a run is `Sync.enqueue/3` (`ConfluencePhxMirror.Desktop.Jobs`), on the
  queue this build already runs — so the press produces a job, the job a row in
  `sync_runs`, and the screen follows that row rather than a task in the web
  server. Stopping it is `Sync.cancel/2`, which the run honours at its next page.

  Everything is answered on loopback, for the webview the tool itself opened.
  There is no sign-in, because there is one reader and the window is the only
  way in — which is also why the token in the form is written straight to the
  OS credential store and never echoed back.
  """

  use Plug.Router

  alias ConfluencePhxMirror.Desktop.{Archive, Catalogue, Jobs, Settings, Spaces, Web.Page}
  alias ConfluencePhxMirror.Desktop.Web.Paint
  alias ConfluencePhxMirror.Export
  alias ConfluencePhxMirror.Trash

  # Every space the source lists travels to the window, and the window's filter is
  # the search: two filters over two different sets — a page of rows here, what
  # that page held there — meant typing found only what the server had already
  # sent, and pressing Enter was the only way to look further. A site's space list
  # is a few hundred rows, and this is a local window with a list already in
  # memory.

  plug :match
  plug Plug.Parsers, parsers: [:urlencoded]
  plug :dispatch

  # The tool's home: what this workspace is, and the way into the mirror, its
  # admin area, and the two screens that are this router's own.
  get "/__tool" do
    send_resp(conn, 200, Page.home())
  end

  get "/__tool/setup" do
    send_resp(conn, 200, Page.setup(%{}))
  end

  post "/__tool/setup" do
    attrs = %{
      site: conn.params["site"],
      edition: conn.params["edition"],
      auth_mode: conn.params["auth_mode"],
      issuer: conn.params["issuer"],
      token_url: conn.params["token_url"],
      client_id: conn.params["client_id"],
      scope: conn.params["scope"],
      email: conn.params["email"],
      secret: conn.params["secret"],
      workspace: conn.params["workspace"]
    }

    # A saved connection is a connection to a site whose spaces nobody has
    # chosen yet, so the next thing to do is the one that uses it: choosing
    # spaces. Landing on the mirror showed a catalogue the save had not touched,
    # under a site the person had not picked anything from — first run and the
    # fifth both.
    case Settings.configure(attrs) do
      :ok ->
        conn
        |> put_resp_header("location", "/__tool/spaces")
        |> send_resp(303, "")

      {:error, reason} ->
        # 422 rather than a redirect: the browser keeps the form it submitted,
        # and the message is about what it sent.
        send_resp(
          conn,
          422,
          Page.setup(%{
            site: attrs.site,
            edition: attrs.edition,
            auth_mode: attrs.auth_mode,
            issuer: attrs.issuer,
            token_url: attrs.token_url,
            client_id: attrs.client_id,
            scope: attrs.scope,
            email: attrs.email,
            workspace: attrs.workspace,
            error: explain(reason)
          })
        )
    end
  end

  # The form's *Test connection*: does what is typed here reach that site, and as
  # whom? Asked before anything is written, because a token that does not work is
  # one answer now and a failed first sync tomorrow.
  #
  # JSON, because the window writes the sentence under the button: an answer that
  # navigates would take the form — and everything typed into it — away.
  post "/__tool/setup/test" do
    answer =
      case Settings.probe(conn.params) do
        {:ok, who} -> %{"ok" => true, "detail" => answered(who)}
        {:error, reason} -> %{"ok" => false, "detail" => explain_test(reason)}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(answer))
  end

  # Another workspace: the catalogue is reopened on that folder, so the press
  # lands on the mirror it just switched to — or on the connection form, for a
  # folder that has never held a site.
  post "/__tool/switch" do
    case Settings.switch(conn.params["workspace"] || "") do
      :ok ->
        redirect_to(conn, if(Settings.configured?(), do: "/", else: "/__tool/setup"))

      {:error, :unknown_workspace} ->
        send_resp(
          conn,
          404,
          Page.setup(%{error: "That workspace is not in the library any more."})
        )
    end
  end

  # The tidier layout, for a workspace that predates the library: the same files,
  # renamed into a folder of their own, so a second site has somewhere to go.
  post "/__tool/separate" do
    case Settings.separate(conn.params["workspace"] || "") do
      :ok ->
        redirect_to(conn, "/__tool")

      {:error, reason} ->
        send_resp(conn, 409, Page.setup(%{error: explain(reason)}))
    end
  end

  get "/__tool/state" do
    send_resp(conn, 200, JSON.encode_to_iodata!(state()))
  end

  # A window saying what it drew. `POST` is the window's own word, sent by the
  # one line of script every tool screen carries (see `ConfluencePhxMirror.
  # Desktop.Web.Paint`); `GET` is for whatever started the window and wants to
  # know, which is the smoke test that launches the real executable.
  #
  # "Not yet" is 503 and not 404: a window that has drawn nothing and an endpoint
  # that does not exist are different faults, and a test that cannot tell them
  # apart reports the wrong one.
  post "/__tool/painted" do
    conn = fetch_query_params(conn)

    Paint.drawn(%{
      path: conn.query_params["path"],
      title: conn.query_params["title"],
      heading: conn.query_params["heading"],
      fields: String.split(conn.query_params["fields"] || "", ","),
      button: conn.query_params["button"]
    })

    send_resp(conn, 204, "")
  end

  get "/__tool/painted" do
    case Paint.last_drawn() do
      nil ->
        send_resp(conn, 503, "no window has drawn a screen yet\n")

      seen ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, Paint.describe(seen))
    end
  end

  # Reveals the workspace in the desktop's own file manager. It is the one place
  # this app acts on the person's machine, and it only ever *shows* a folder it
  # already owns: deleting the catalogue is how somebody starts over, and that
  # decision belongs in Finder, where it can be seen and undone, not behind a
  # button in here.
  post "/__tool/open-folder" do
    case reveal(Settings.root()) do
      :ok ->
        conn |> put_resp_header("location", "/__tool") |> send_resp(303, "")

      {:error, reason} ->
        send_resp(conn, 500, Page.folder_problem(reason))
    end
  end

  # Forgetting a space is the one removal this tool offers: the key stops being
  # mirrored and what is already here goes to the trash, where the holding period
  # and the mirror's own trash screen still apply. Same act as removing the key
  # from the configured set in the admin area, with a button — a window has no
  # `/admin/spaces` to go to, and a catalogue it is no longer configured to keep
  # used to be something nobody could say anything about.
  post "/__tool/forget" do
    case Trash.forget(ConfluencePhxMirror.Audit.system_actor(), conn.params["space"] || "") do
      {:ok, _removed} ->
        conn |> put_resp_header("location", "/__tool/spaces") |> send_resp(303, "")

      {:error, reason} ->
        send_resp(conn, 400, Page.problem(reason))
    end
  end

  get "/__tool/spaces" do
    query = String.trim(conn.params["q"] || "")

    # A screen whose controls cannot work says so and stops, rather than listing
    # spaces that cannot be mirrored and leaving a person to find out by pressing
    # something. The sidebar still works: the way out of a blocked state is
    # another screen, and that is navigation rather than a control.
    case blocked() do
      nil -> list_spaces(conn, query)
      reason -> send_resp(conn, 200, Page.blocked(reason))
    end
  end

  defp list_spaces(conn, query) do
    case Spaces.list() do
      {:ok, spaces} ->
        matching = filter(spaces, query)
        status = Spaces.state()

        send_resp(
          conn,
          200,
          Page.spaces(matching, Catalogue.page_counts(), %{
            query: query,
            notice: notice(conn.params["notice"]),
            known: length(spaces),
            matching: length(matching),
            # What this catalogue holds, which is not the same question as what
            # the site lists: a space here with no pages is still a space that
            # can be let go of.
            held: MapSet.new(ConfluencePhxMirror.Mirror.list_spaces(), & &1.key),
            # The spaces with something queued or in flight, which is where a
            # *Stop* belongs.
            working: Jobs.working(),
            # Where this list came from, said by the list itself: a screen that
            # named the configured site while drawing the bundled sample's
            # spaces is trap 31.
            where: if(ConfluencePhxMirror.Confluence.Source.demo?(), do: :sample, else: :site),
            # A list being replaced underneath a person is not one to press a
            # button about: every control is drawn disabled until the answer
            # that matters is in hand.
            loading: status.refreshing?,
            status: if(status.refreshing?, do: "Asking the site for its space list again…"),
            run: Jobs.status()
          })
        )

      # Nothing is fetched in the request: no screen waits on Confluence, and a
      # slow site shows what is happening instead of a blank window — with no
      # list and no controls, because there is nothing yet to act on. The fetch
      # itself belongs to the boot, to a saved connection, or to the retry this
      # branch's failure case makes once — not to a page that reloads every
      # second, which asked an unreachable site again on every reload.
      :loading ->
        send_resp(
          conn,
          200,
          Page.loading("Asking #{Settings.site() || "the site"} for its spaces.")
        )

      # The failure is kept, so opening the screen again asks a second time rather
      # than showing yesterday's answer forever — which is what a fresh machine did,
      # having cached the "no token" failure from boot.
      {:error, reason} ->
        Spaces.refresh()
        send_resp(conn, 502, Page.problem(reason))
    end
  end

  # The words a screen answers a press with, named by the press that produced
  # them: a query parameter carries the sentence, so no state has to be kept.
  defp notice("already_queued"),
    do: "Those spaces are already in the queue — nothing was added."

  defp notice(_none), do: nil

  # What stops this tool from working, in the words a person needs.
  defp blocked do
    cond do
      ConfluencePhxMirror.Sites.conflict() ->
        "This folder belongs to another site. Open the connection and set the tool up for that site."

      not Settings.configured?() ->
        "This tool is not connected to a site yet. Open the connection and name the site and a token."

      true ->
        nil
    end
  end

  # A run is started and then left alone: the screen it leaves you on follows
  # it, so a mirror that takes an hour does not take an hour of your attention.
  post "/__tool/mirror" do
    case blocked() do
      nil -> start_from_form(conn)
      reason -> send_resp(conn, 409, Page.blocked(reason))
    end
  end

  # One press, and the selection decides what it means: nothing ticked is the
  # list the filter shows, anything ticked is exactly those spaces. Either way
  # the press *is* the decision about what this workspace mirrors — the number on
  # the button is the set that runs, and a press that queued a different set from
  # the one it counted is how "Mirror 4 spaces" mirrored one.
  defp start_from_form(conn) do
    case selected_spaces(conn) do
      [] ->
        bulk_start(conn, String.trim(conn.params["q"] || ""))

      keys ->
        started(conn, Jobs.start_mirror(keys, label_for(keys), remember: true))
    end
  end

  defp label_for([key]), do: key
  defp label_for(keys), do: "#{length(keys)} spaces"

  # `space` arrives once per ticked box: one value, a list, or absent.
  defp selected_spaces(conn) do
    conn.params
    |> Map.get("space")
    |> List.wrap()
    |> Enum.map(&String.trim(to_string(&1)))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  # The one control the run screen needs. A run stops at its next page, so the
  # answer is the run's row, not this request's: the screen reloads and says
  # what the run says.
  post "/__tool/cancel" do
    {:ok, _stopped} = Jobs.cancel()
    redirect_to(conn, "/__tool/mirror")
  end

  post "/__tool/mirror_all" do
    case blocked() do
      nil -> bulk_start(conn, String.trim(conn.params["q"] || ""))
      reason -> send_resp(conn, 409, Page.blocked(reason))
    end
  end

  # One space at a time: a bulk run is a queue of them, and the row a person is
  # looking at is the one they want stopped.
  post "/__tool/stop" do
    {:ok, _stopped} = Jobs.stop_space(String.trim(conn.params["space"] || ""))
    redirect_to(conn, "/__tool/spaces")
  end

  # A bulk run copies what this workspace is configured for — every space the
  # site lists when nothing is — which is why it never rewrites that set.
  defp bulk_start(conn, query) do
    case Spaces.list() do
      {:ok, spaces} ->
        configured = ConfluencePhxMirror.Sync.SpaceScope.added()
        keys = spaces |> filter(query) |> Enum.map(& &1.key) |> configured_only(configured)

        started(
          conn,
          Jobs.start_mirror(keys, bulk_label(keys, query, configured), remember: false)
        )

      # Still being fetched: send them back to the screen that shows it, rather
      # than mirroring a list that is not there yet.
      _loading_or_failed ->
        redirect_to(conn, "/__tool/spaces")
    end
  end

  # A bulk run copies what this workspace is configured for. With nothing
  # configured that is every space the site lists; with a set, it is that set —
  # the button is "copy what I asked for", not "copy everything and rewrite what
  # I asked for", which is how a workspace configured for one space came to hold a
  # hundred it was never meant to.
  #
  # The comparison is the scope's, not a string match: the listing carries the
  # key as *the site spells it* (`ds` on an install that created it lower-case,
  # whose routes are case-sensitive) while the set holds the mirror's own
  # spelling (`DS`). Matching the strings dropped exactly those spaces from a
  # bulk press — the button counted four and the queue held three.
  defp configured_only(keys, []), do: keys

  defp configured_only(keys, configured),
    do: Enum.filter(keys, &ConfluencePhxMirror.Sync.SpaceScope.import?(configured, &1))

  defp bulk_label(keys, query, configured) do
    count = length(keys)

    cond do
      query != "" -> "#{count} spaces matching #{inspect(query)}"
      configured == [] -> "all #{count} spaces"
      true -> "the #{count} configured space#{if count == 1, do: "", else: "s"}"
    end
  end

  # The live filter. Served rather than inlined: the page is generated HTML, but
  # a script tag pointing at one file is still the only copy of it.
  #
  # `no-store`, because the tool has no version in its URLs: a cached copy of
  # this file is a screen whose filter silently stops typing, which is exactly
  # how it was reported ("the filter is not live"). Two kilobytes is not worth
  # that.
  get "/__tool/assets/app.js" do
    conn
    |> put_resp_content_type("text/javascript")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(200, Page.script())
  end

  get "/__tool/mirror" do
    send_resp(conn, 200, Page.mirror(Jobs.status()))
  end

  # The archive is a file that leaves the tool, so it is built first and then
  # sent as a file: a length and ranges are what a download needs to be
  # resumed, and generating the bytes per request gives neither.
  get "/__tool/export" do
    send_resp(conn, 200, Page.export(Archive.status(), Archive.path()))
  end

  post "/__tool/export" do
    _ = Archive.prepare()
    conn |> put_resp_header("location", "/__tool/export") |> send_resp(303, "")
  end

  get "/__tool/export/site.zip" do
    case Archive.status() do
      {:ready, %{bytes: bytes}} ->
        conn
        |> put_resp_content_type("application/zip")
        |> put_resp_header("content-disposition", attachment())
        |> send_file(200, Archive.path(), 0, bytes)

      _not_ready ->
        send_resp(conn, 404, "The archive has not been built yet.")
    end
  end

  # What the banner polls. Small and frequent, which is why it is its own route
  # rather than a page.
  get "/__tool/status" do
    send_resp(conn, 200, JSON.encode_to_iodata!(Jobs.status()))
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  # What the shell asks to decide whether to show the form: the same question
  # the first-run redirect asks, answered as data.
  defp state do
    case Settings.readiness() do
      :ready ->
        %{readiness: "ready", site: Settings.site(), workspace: Settings.workspace()}

      {:needs, missing} ->
        %{readiness: "needs", missing: Enum.map(missing, &Atom.to_string/1)}
    end
  end

  # Where a start leaves the screen. Started: the list, which follows the run.
  # Refused: the run screen, which says which run is going or what stopped it —
  # a redirect that hides the answer is how a button appears to do nothing.
  defp started(conn, {:ok, :started}), do: redirect_to(conn, "/__tool/spaces")

  # Answered where the press was: the picker's own line says nothing was added,
  # rather than a page titled "Not started" that a person has to read to learn
  # their press landed on a queue already holding those spaces.
  defp started(conn, {:error, :already_queued}),
    do: redirect_to(conn, "/__tool/spaces?notice=already_queued")

  defp started(conn, {:error, :nothing_to_do}), do: redirect_to(conn, "/__tool/spaces")

  # Anything else is the tool declining, and a refusal has to be readable where
  # the press happened: a redirect to the run screen would show whatever ran last.
  defp started(conn, {:error, reason}), do: send_resp(conn, 409, Page.refused(reason))

  defp redirect_to(conn, path) do
    conn |> put_resp_header("location", path) |> send_resp(303, "")
  end

  # Case-insensitive, on the key as well as the name, and every word has to
  # match — the same rule the mirror's own search uses, so a phrase narrows
  # rather than being one odd substring. A person looking for ENG types ENG,
  # not "Engineering".
  defp filter(spaces, ""), do: spaces

  defp filter(spaces, query) do
    words = query |> String.downcase() |> String.split(~r/\s+/u, trim: true)

    Enum.filter(spaces, fn space ->
      haystack = String.downcase(space.name) <> " " <> String.downcase(space.key)
      Enum.all?(words, &String.contains?(haystack, &1))
    end)
  end

  # The name the browser files it under: the site's own name and the moment it
  # was copied, so two copies of one site are two files rather than a prompt.
  defp attachment do
    ~s(attachment; filename="#{Export.site_archive_name()}")
  end

  # Who the site says the connection is, in one sentence a person can check
  # against what they typed. The door is the client's own word for what it sent —
  # "a session cookie" — because a `401` from a cookie and a `401` from a token
  # read alike and are repaired differently.
  defp answered(who) do
    name = who[:display_name] || who[:email] || who[:account_id] || "an unnamed account"

    case who[:door] do
      nil -> "Signed in as #{name}."
      door -> "Signed in as #{name}, with #{door}."
    end
  end

  # What the connection test can be told, in the words the client used. A site
  # refusal is not a configuration mistake — everything was present and the site
  # said no — which is why it is not folded into the clauses above.
  defp explain_test({:unauthorized, detail}) do
    "The site refused the credential (401 Unauthorized). A token that was revoked " <>
      "and a session cookie whose session ended are refused the same way." <> quoted(detail)
  end

  defp explain_test({:forbidden, detail}) do
    "The site accepted the credential but does not allow it to read its own account " <>
      "(403 Forbidden)." <> quoted(detail)
  end

  defp explain_test({:transport, reason}),
    do: "The site could not be reached (#{inspect(reason)}). Check the address."

  defp explain_test({:http, status, detail}),
    do: "The site answered #{status}." <> quoted(detail)

  defp explain_test(:invalid_json),
    do: "The address answered, but not with Confluence's API — check that the site is right."

  # The form's own refusals read as they do when the form is submitted.
  defp explain_test(:site_required), do: explain(:site_required)
  defp explain_test({:invalid_site, _site} = refusal), do: explain(refusal)
  defp explain_test({:secret_required, _kind} = refusal), do: explain(refusal)

  # A provider that would not issue a token: the provider's answer, in its own
  # words, is the repair ("the required field 'scope' is missing").
  defp explain_test(reason), do: ConfluencePhxMirror.Auth.ClientCredentials.describe(reason)

  defp quoted(nil), do: ""
  defp quoted(detail) when is_binary(detail), do: " The site said: #{detail}"
  defp quoted(_other), do: ""

  # The reason as a sentence, because the form shows it to a person.
  #
  # These four are the whole set `Settings.configure/1` can return, and the
  # compiler says so: it reports any further clause as unreachable. A new
  # failure worth explaining should fail loudly here rather than be swallowed by
  # a catch-all.
  defp explain(:site_required), do: "A site URL is needed."

  defp explain(:secret_required),
    do:
      "A token is needed for this site. A token stored for one address is never sent to another."

  defp explain({:secret_required, kind}) do
    "A #{ConfluencePhxMirror.Desktop.Settings.secret_noun(kind)} is needed for this site: " <>
      "a secret saved for another way of signing in is not this one, and one " <>
      "saved for another address is never sent to this one."
  end

  defp explain({:invalid_site, site}), do: "#{site} is not a URL this tool can use."

  defp explain({:secret_not_stored, reason}) do
    "The site and folder were saved, but the token could not be stored in this " <>
      "machine's keychain (#{inspect(reason)}). Unlock the login keychain and save " <>
      "the connection again."
  end

  defp explain({:cannot_create, path, reason}),
    do: "The folder #{path} could not be created (#{reason})."

  # Two workspaces cannot share one folder, and a folder that already holds a
  # catalogue belongs to somebody: the move says so rather than merging two
  # catalogues under one name.
  defp explain({:folder_taken, path}),
    do:
      "#{path} already holds a workspace. Choose another name, or open that one " <>
        "from the list instead."

  defp explain(:already_queued),
    do:
      "Those spaces are already in the queue — nothing was added. The mirror reads one space at a time."

  defp explain(:already_there),
    do: "That workspace already keeps its files in a folder of its own."

  defp explain(:not_shared),
    do: "That workspace is not in the library folder, so there is nothing to move."

  defp explain({:cannot_move, path, reason}),
    do: "#{path} could not be moved (#{reason}). Nothing else was touched."

  defp explain({:not_writable, path, reason}),
    do: "The folder #{path} exists but cannot be written to (#{reason})."

  # `open` on macOS, `xdg-open` on Linux, `explorer` on Windows — the tool's own
  # machine and a folder it already owns. The folder is created first, because an
  # empty workspace is still a folder a person may want to look at (and the one
  # they delete to start over). A failure is reported, not raised: a missing file
  # manager is not a reason to take the screen down.
  defp reveal(path) do
    with :ok <- Settings.ensure_root() do
      case System.cmd(file_manager(), [path], stderr_to_stdout: true) do
        {_output, 0} ->
          :ok

        {output, code} ->
          {:error, "the folder could not be opened (exit #{code}): #{String.trim(output)}"}
      end
    end
  end

  defp file_manager do
    case :os.type() do
      {:win32, _} -> "explorer"
      {:unix, :darwin} -> "open"
      {:unix, _} -> "xdg-open"
    end
  end
end
