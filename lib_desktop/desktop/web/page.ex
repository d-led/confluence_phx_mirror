defmodule ConfluencePhxMirror.Desktop.Web.Page do
  @moduledoc """
  The two documents the tool serves: the form a first run shows, and the stand-in
  for the main screen until there is a mirror to show.

  They are strings rather than templates because there are two of them and they
  share nothing: a template engine would be a dependency and a directory for
  about sixty lines of markup. The stylesheet is inline for the same reason —
  the sidecar serves loopback to a webview, so there is no cache to warm and no
  round trip to save.
  """

  alias ConfluencePhxMirror.Desktop.{Settings, Workspaces}
  alias ConfluencePhxMirror.Mirror.Space
  alias ConfluencePhxMirror.Sites

  @doc """
  The configuration form.

  `assigns` may carry `:site`, `:edition`, `:email` and `:workspace` to keep what
  was typed, and `:error` to say why the last submission was not accepted — a
  form that clears itself and says nothing is the one thing a first run must not
  do.
  """
  @spec setup(map()) :: String.t()
  def setup(assigns \\ %{}) do
    # What is already known is already filled in: what this workspace recorded,
    # and — on a machine that was provisioned rather than set up — what the
    # environment suggests. Filling the field is all a suggestion does; the form
    # still has to be saved for the tool to use it.
    site = escape(assigns[:site] || Settings.site() || Settings.suggested_site() || "")
    email = escape(assigns[:email] || Settings.email() || Settings.suggested_email() || "")
    folder = escape(assigns[:workspace] || "")
    home = Workspaces.home()

    edition =
      Settings.edition(assigns[:edition] || Settings.suggested_edition() || Settings.edition())

    auth = Settings.client_settings()
    auth_mode = assigns[:auth_mode] || Settings.auth_mode()

    rate = Settings.rate()
    rate_requests = escape(assigns[:rate_requests] || Integer.to_string(rate.requests))
    rate_per = assigns[:rate_per] || rate.per

    token_url = escape(assigns[:token_url] || auth.token_url || "")
    issuer = escape(assigns[:issuer] || auth.issuer || "")
    client_id = escape(assigns[:client_id] || auth.client_id || "")
    scope = escape(assigns[:scope] || auth.scope || "")

    # Whether a token is already stored for *this* site decides whether the field
    # is required, and nothing else. The stored value is never rendered: a secret
    # in a page's HTML is a secret in a screenshot, a cache and every extension
    # with a content script — and, worse, a token the browser would carry into
    # whatever address is typed next. Blank means "keep this site's token", and
    # a changed site has no token to keep.
    # Three things come out of one question: whether the field is required, what
    # the line under it says, and what an empty field shows. An empty password box
    # beside a stored token read as a token that had not been saved — the words
    # were there, but the field looked like nothing was kept. The placeholder is a
    # hint, never the value: the stored token is still not in this page.
    {secret_required, secret_placeholder, secret_hint} = secret_field_state(auth_mode)

    error =
      case assigns[:error] do
        nil -> ""
        message -> ~s(<p class="error" role="alert">#{escape(message)}</p>)
      end

    document(
      "Set up the mirror",
      """
      <h1>Connect to Confluence</h1>
      <p class="lede">
        The tool keeps a copy of the pages you choose in a folder on this machine.
        Nothing is sent anywhere except the site you name here.
      </p>
      #{error}
      #{workspaces_panel()}
      <form method="post" action="/__tool/setup" autocomplete="off">
        <label>
          <span>Site URL</span>
          <input name="site" type="text" required placeholder="acme.atlassian.net"
                 inputmode="url" autocapitalize="off" spellcheck="false"
                 value="#{site}" autofocus>
          <small>Leave the <code>https://</code> off if you like — it is assumed.</small>
        </label>
        <label>
          <span>Confluence edition</span>
          <select name="edition">
            <option value="cloud"#{if edition == "cloud", do: " selected"}>Cloud</option>
            <option value="data_center"#{if edition == "data_center", do: " selected"}>Data Center / Server</option>
          </select>
          <small>
            A Cloud site is read at <code>/wiki/rest/api</code> and signs in with an
            Atlassian API token. A Data Center install is read at <code>/rest/api</code>
            on its own address and signs in with a personal access token.
          </small>
        </label>
        <label>
          <span>How it signs in</span>
          <select name="auth_mode">
            <option value="token"#{if auth_mode != "client_credentials", do: " selected"}>A personal or API token</option>
            <option value="client_credentials"#{if auth_mode == "client_credentials", do: " selected"}>An application (client credentials)</option>
            <option value="cookie"#{if auth_mode == "cookie", do: " selected"}>A browser session (JSESSIONID)</option>
          </select>
          <small>
            An application signs in as itself: the value below is its client secret,\s
            and the token is fetched from the provider and renewed before it expires.\s
            A browser session wants the cookie itself (<code>JSESSIONID=…</code>), which\s
            stops working when the session does — the connection can be repaired here, at any time.
          </small>
        </label>
        <label data-auth="client_credentials">
          <span>Issuer</span>
          <input name="issuer" type="text" value="#{issuer}" spellcheck="false"
                 placeholder="https://id.example.com/realms/acme">
          <small>
            The provider's base address, and the tool asks it where its tokens come from
            (<code>/.well-known/openid-configuration</code>). Entra ID, Google, Keycloak,
            Okta and Auth0 all publish one — no provider's address is built into this form.
          </small>
        </label>
        <label data-auth="client_credentials">
          <span>Token URL</span>
          <input name="token_url" type="text" value="#{token_url}" spellcheck="false"
                 placeholder="Filled in from the issuer">
          <small>
            Only for a provider that publishes no OpenID document: the endpoint the token is
            asked for at. When both are given, this one wins.
          </small>
        </label>
        <label data-auth="client_credentials">
          <span>Client ID</span>
          <input name="client_id" type="text" value="#{client_id}" spellcheck="false">
        </label>
        <label data-auth="client_credentials">
          <span>Scope</span>
          <input name="scope" type="text" value="#{scope}" spellcheck="false"
                 placeholder="Optional">
          <small>
            Sent only when it is filled in, because an endpoint that wanted none refuses an
            empty one. Some providers require it; Entra ID, for one, wants the client's own
            id and <code>.default</code>.
          </small>
          <small>
            Not every provider offers this way of signing in. GitHub's OAuth Apps have no
            client-credentials grant at all — a GitHub <em>App</em> signs a JWT with its
            private key and exchanges that for an installation token, which a client id and
            a secret cannot stand in for.
          </small>
        </label>
        <label data-auth="token" data-edition="cloud">
          <span>Account e-mail</span>
          <input name="email" type="email" placeholder="you@acme.com" value="#{email}">
          <small>Cloud only, and only for a token: a Data Center personal access token has no account beside it, and an application signs in as itself.</small>
        </label>
        <label>
          <span data-auth="token">API token</span>
          <span data-auth="client_credentials">Client secret</span>
          <span data-auth="cookie">Session cookie</span>
          <input name="secret" type="password" value=""#{secret_required}#{secret_placeholder} autocomplete="off">
          <small data-auth="token">#{secret_hint}</small>
          <small data-auth="client_credentials">The application's own secret. The token endpoint comes from the issuer above, and the token is renewed before it expires.</small>
          <small data-auth="cookie">The cookie itself, as the browser holds it: <code>JSESSIONID=…</code>. It stops working when the session does.</small>
        </label>
        <label data-edition="data_center">
          <span>Reading pace</span>
          <span class="pace">
            <input name="rate_requests" type="number" min="1" max="999999999"
                   step="1" inputmode="numeric" value="#{rate_requests}">
            <span class="per">per</span>
            <select name="rate_per">
              #{for unit <- ~w(second minute hour) do
        ~s(<option value="#{unit}"#{if unit == rate_per, do: " selected"}>#{unit}</option>)
      end}
            </select>
          </span>
          <small>
            How fast this tool may read the site — "2 per second", "60 per minute".
            A Data Center install has no published limit, so this is politeness
            rather than a ceiling; a mirror reads one space at a time either way.
          </small>
        </label>
        <label>
          <span>Folder name</span>
          <input name="workspace" type="text" value="#{folder}" spellcheck="false"
                 placeholder="#{escape(Workspaces.suggested_slug(Settings.site() || Settings.suggested_site()))}">
          <small>
            One folder per site, under <code>#{escape(home)}</code>. Leave it empty
            and the site's own address names the folder. Saving a site that already
            has one opens that workspace instead of making a second copy.
          </small>
        </label>
        <button type="submit">Save and continue</button>
      </form>
      <script>
        // The form asks one set of questions per way of signing in, and the
        // edition decides whether an account is part of it. Showing every field
        // at once asked a Data Center reader for a Cloud e-mail and a person with
        // a token for a client secret — and choosing another way of signing in
        // changed nothing on screen, which reads as a form that is not listening.
        (function () {
          var form = document.querySelector('form[action="/__tool/setup"]');
          if (!form) return;
          var auth = form.querySelector('[name="auth_mode"]');
          var edition = form.querySelector('[name="edition"]');
          function chosen(attribute, value) {
            return attribute.split(" ").indexOf(value) !== -1;
          }
          function apply() {
            form.querySelectorAll("[data-auth], [data-edition]").forEach(function (field) {
              var authOk = !field.dataset.auth || chosen(field.dataset.auth, auth.value);
              var editionOk = !field.dataset.edition || chosen(field.dataset.edition, edition.value);
              field.hidden = !(authOk && editionOk);
            });
          }
          auth.addEventListener("change", apply);
          edition.addEventListener("change", apply);
          apply();
        })();
      </script>
      """,
      # The first run is one question and gets the whole window; coming back to
      # change the connection is a place you are in, and a window has no back
      # button, so that one keeps the sidebar.
      nav: not Settings.first_run?(),
      current: "/__tool/setup"
    )
  end

  # The library, as a list to choose from. Several sites are several folders, and
  # retyping the address of one that is already here is how a second catalogue of
  # the same wiki appears — so the folders that exist are on the screen that
  # connects a site, and opening one is a press.
  defp workspaces_panel do
    case Workspaces.list() do
      [] ->
        ""

      workspaces ->
        """
        <section class="workspaces">
          <h2>Workspaces on this machine</h2>
          <p class="hint">Every folder in <code>#{escape(Workspaces.home())}</code>. Opening
          one switches the window to that site, and its catalogue stays with it.</p>
          <ul class="workspaces-list">#{Enum.map_join(workspaces, "", &workspace_row/1)}</ul>
        </section>
        """
    end
  end

  defp workspace_row(workspace) do
    """
    <li#{if workspace.current?, do: ~s( aria-current="true"), else: ""}>
      <strong>#{escape(workspace.name)}</strong>
      <small>#{escape(workspace.site || "not connected yet")} · #{escape(workspace.root)}</small>
      #{open_workspace(workspace)}
    </li>
    """
  end

  defp open_workspace(%{current?: true}) do
    ~s(<span class="current">open</span>)
  end

  defp open_workspace(workspace) do
    """
    <form method="post" action="/__tool/switch" class="inline">
      <input type="hidden" name="workspace" value="#{escape(workspace.slug)}">
      <button type="submit" class="secondary">Open</button>
    </form>
    """
  end

  @doc "The tool's home: what this workspace is, and what to do next."
  @spec home() :: String.t()
  def home do
    case Settings.readiness() do
      :ready ->
        document(
          "Confluence mirror export",
          """
          <h1>Ready</h1>
          #{refusal_notice()}
          #{token_notice()}
          #{site_warning()}
          <p class="lede">This workspace mirrors <strong>#{escape(Settings.site() || "")}</strong>.</p>
          #{workspace_notice()}
          #{way_forward("/__tool/spaces", "Choose spaces to mirror")}
          <dl>
            <dt>Folder</dt><dd>#{escape(Settings.root())}</dd>
            <dt>Attachments</dt><dd>#{escape(Settings.blobs())}</dd>
          </dl>
          #{workspace_actions()}
          """,
          current: "/__tool"
        )

      {:needs, missing} ->
        document(
          "Confluence mirror export",
          """
          <h1>Not connected yet</h1>
          #{site_warning()}
          <p class="lede">Everything works on what is in the folder below — mirroring
          is what needs a site and a token.</p>
          #{workspace_notice()}
          <p class="error" role="status">Still needed: #{Enum.map_join(missing, ", ", &Atom.to_string/1)}</p>
          #{way_forward("/__tool/setup", "Connect to Confluence")}
          <dl>
            <dt>Folder</dt><dd>#{escape(Settings.root())}</dd>
          </dl>
          #{workspace_actions()}
          """,
          current: "/__tool"
        )
    end
  end

  # Which of the library's workspaces this window is looking at. A mirror of
  # several sites is several folders, and a screen that never named the open one
  # would leave a person unable to tell which catalogue they are reading.
  defp workspace_notice do
    case Enum.find(Workspaces.list(), & &1.current?) do
      nil ->
        ""

      workspace ->
        """
        <p class="where">Workspace <strong>#{escape(workspace.name)}</strong>
        <span class="hint">#{count(Workspaces.list())} on this machine ·
        <a href="/__tool/setup">switch or add one</a></span></p>
        #{separate_form(workspace)}
        """
    end
  end

  defp count([_one]), do: "1 workspace"
  defp count(workspaces), do: "#{length(workspaces)} workspaces"

  # A workspace from before the library keeps its catalogue in the library folder
  # itself. It is not moved behind anybody's back: the files are theirs, and a
  # rename nobody asked for is how a person loses their trust in a tool that
  # already holds their mirror. So it is said, and it is one press.
  defp separate_form(workspace) do
    if workspace.shared? do
      """
      <div class="notice" role="status">
        <strong>This workspace keeps its files in the library folder itself.</strong>
        That is the layout the tool had before it could hold more than one site, and
        it is why a second one has nowhere to go. Pressing the button renames the
        catalogue, the attachments and the record into
        <code>#{escape(Path.join(Workspaces.home(), workspace.slug))}</code> —
        nothing is copied, and nothing is deleted.
        <form method="post" action="/__tool/separate" class="inline">
          <input type="hidden" name="workspace" value="#{escape(workspace.slug)}">
          <button type="submit" class="secondary">Move it into its own folder</button>
        </form>
      </div>
      """
    else
      ""
    end
  end

  # The way forward is a button, and it is the only one: this screen used to lead
  # with "Show the folder in Finder", so the biggest thing on it opened a file
  # manager and the next step was a sentence with a link in it.
  defp way_forward(href, label) do
    ~s(<p class="actions"><a class="button primary" href="#{href}">#{label}</a></p>)
  end

  # "Ready" over a workspace the site refuses is a lie a person cannot act on:
  # everything the tool asked for is present, and none of it works. The refusal is
  # the site's own words, and the fix is one press away.
  defp refusal_notice do
    case ConfluencePhxMirror.Desktop.Health.auth_refused_status() do
      nil ->
        ""

      %{status: status, detail: detail} ->
        if is_nil(detail) do
          refusal("The site refused these credentials (HTTP #{status}).")
        else
          refusal("The site refused these credentials (HTTP #{status}): #{escape(detail)}")
        end
    end
  end

  # A workspace signing in as an application never reaches the site without a
  # token, and the provider's answer is the repair. It is quoted here for the
  # same reason the log quotes it: "the required field 'scope' is missing" is a
  # sentence somebody can act on, and "Ready" over a workspace that has no token
  # is not.
  defp token_notice do
    case ConfluencePhxMirror.Desktop.Health.provider_refused_status() do
      nil ->
        ""

      reason ->
        answer = ConfluencePhxMirror.Auth.ClientCredentials.describe(reason)

        """
        <p class="error" role="alert" id="token-not-fetched">
          No token could be fetched for this workspace: #{escape(answer)}.
          <a href="/__tool/setup">Open the connection</a> and check what the
          provider asked for — an issuer, a client id, and a scope when the
          provider requires one. The tool asks again every 30 seconds.
        </p>
        """
    end
  end

  defp refusal(sentence) do
    """
    <p class="error" role="alert" id="credentials-refused">
      #{sentence}
      <a href="/__tool/setup">Open the connection</a> and paste a working one — a
      session cookie expires, and a token can be revoked.
    </p>
    """
  end

  # A folder that belongs to one site and an app set up for another is what a
  # lost settings file looks like. It is not a reason to die — reads are safe,
  # because nothing is written — but it is not something to leave unsaid either:
  # the tool would show the folder's content under the wrong name and refuse
  # every sync for a reason the person cannot guess.
  defp site_warning do
    case Sites.conflict() do
      nil ->
        ""

      %{recorded: recorded, recorded_url: url, configured: configured} ->
        """
        <div class="error" role="alert">
          <strong>This folder belongs to #{escape(recorded)}#{address(url)}, but the
          tool is set up for #{escape(configured)}.</strong>
          Reading works; mirroring is refused until the two agree, because one
          catalogue cannot hold two sites. Set the connection up for
          #{escape(recorded)} below, or start over in a folder of its own.
        </div>
        """
    end
  end

  defp address(nil), do: ""
  defp address(url), do: " (#{escape(url)})"

  @doc """
  Said when the folder could not be opened, with the reason the system gave.

  A screen that says nothing after a button is a button that looks broken, and
  the folder is the one thing here a person is expected to handle themselves.
  """
  @spec folder_problem(String.t()) :: String.t()
  def folder_problem(reason) do
    document("Confluence mirror export", """
    <h1>The folder could not be opened</h1>
    <p class="error" role="status">#{escape(reason)}</p>
    <p><a href="/__tool">Back</a></p>
    """)
  end

  # The folder is the tool's own state, and Finder is where a person handles it:
  # deleting it is how somebody starts over, and a delete button in here would be
  # one click away from an empty mirror with no undo. Opening the folder leaves
  # the decision where it can be seen — which is also why it is the quiet button.
  defp workspace_actions do
    """
    <form method="post" action="/__tool/open-folder" class="inline">
      <button type="submit" class="secondary">Show the folder in #{file_manager()}</button>
    </form>
    <p class="hint">To start over, quit the app and delete that folder; the next launch
    makes a new one.</p>
    """
  end

  defp file_manager do
    case :os.type() do
      {:win32, _} -> "File Explorer"
      {:unix, :darwin} -> "Finder"
      {:unix, _} -> "the file manager"
    end
  end

  @doc """
  A screen shown while something is being fetched.

  A blank window with a spinner and no words is its own kind of panic, so this
  says what is being fetched, from where, and that nothing was lost. The page
  checks again itself; there is nothing for a person to press.
  """
  @spec loading(String.t()) :: String.t()
  def loading(message) do
    document(
      "Loading…",
      """
      <div class="spinner" role="status" aria-label="Loading"></div>
      <h1>Still fetching</h1>
      <p class="lede">#{escape(message)}</p>
      <p class="status">This page checks again every second. Nothing is lost if it takes a while.</p>
      """,
      refresh: true
    )
  end

  @doc """
  The spaces the source offers, with what the catalogue already holds.

  A space that has been mirrored before says how many pages it has, so the
  button is a choice between "mirror" and "mirror again" rather than a guess,
  and a space the catalogue holds gets a second one: **Forget**, which stops
  mirroring it and moves what is here to the trash. The two questions are not the
  same — the site listing does not say what this catalogue keeps — so `:held`
  comes from the catalogue, and a space it holds with no pages still gets the
  button.

  `loading: true` draws the same list with **every control disabled** and a note
  saying why. A refresh is one round trip, and a person who presses a button
  during it is pressing a button about a list that is being replaced underneath
  them — the tool mirrored a sample's two spaces that way once. Nothing is
  drawn at all when there is no list yet: `loading/1` is that screen.
  """
  @spec spaces([map()], %{String.t() => non_neg_integer()}, map()) :: String.t()
  def spaces(spaces, counts, meta \\ %{}) do
    matching = Map.get(meta, :matching, length(spaces))
    known = Map.get(meta, :known, matching)
    blocked = if Map.get(meta, :loading, false), do: " disabled", else: ""

    rows = Enum.map_join(spaces, "", &space_row(&1, counts, meta, blocked))

    # The screen has one shape, whether or not a run is going: the line about the
    # run, the two ways to follow it, the one press, the filter, the list. Every
    # piece is drawn in both states, so nothing moves when a run starts or ends —
    # a press that restructures the screen under the hand that pressed it reads as
    # a different screen, which is what "the dialog jumps" was.
    document(
      "Spaces",
      """
      <h1>Spaces</h1>
      <p class="lede">#{spaces_lede(known, meta)}</p>
      #{status_banner(Map.get(meta, :run))}
      #{notice(Map.get(meta, :notice))}
      #{lead_actions()}
      #{bulk(matching, blocked, Map.get(meta, :query, ""))}
      <form method="get" action="/__tool/spaces" class="filter" role="search">
        <input name="q" type="search" value="#{escape(Map.get(meta, :query, ""))}"
               placeholder="Filter by name or key" autofocus>
      </form>
      <ul class="spaces">#{rows}</ul>
      #{if spaces == [], do: ~s(<p class="note">Nothing matches that.</p>), else: ""}
      """,
      current: "/__tool/spaces",
      status: Map.get(meta, :status),
      script: true
    )
  end

  # One space, one press. The control and the thing it starts are the same form,
  # so they cannot disagree about which space it is: a checkbox that reached one
  # form by attribute, counted by a script, and submitted to another was three
  # places for one decision.
  defp space_row(space, counts, meta, blocked) do
    key = Space.normalise_key(space.key)
    mirrored = Map.get(counts, key, 0)

    """
    <li data-search="#{escape(String.downcase(space.name))} #{escape(String.downcase(space.key))}">
      <span class="name">
        <strong>#{escape(space.name)}</strong>
        <small>#{escape(space.key)} · #{state_words(space, mirrored, Map.get(meta, :run))}</small>
      </span>
      #{space_press(space, blocked)}
      #{read_link(key, mirrored)}
      #{stop_form(key, space, meta, blocked)}
      #{forget_form(key, space, meta, blocked)}
    </li>
    """
  end

  defp space_press(space, blocked) do
    split(
      "/__tool/mirror",
      [{"space", space.key}],
      "Mirror",
      "Re-read every page of #{escape(space.name)} from the site, even where it did not change",
      [{"space", space.key}],
      blocked
    )
  end

  # A press with a second, heavier reading behind it: the ordinary one is what a
  # press means (copy what changed), and the one under the caret is "read it all
  # again" — which costs a request per page and is therefore never the default.
  #
  # Two parts, one width: the caret shares the row with the press it belongs to
  # rather than taking a cell of its own, so every button on the screen stays
  # where it was and nothing is added to the width of the layout. `<details>` is
  # the whole mechanism — no script, and a window with JavaScript off still has
  # the second reading.
  defp split(action, fields, label, heavier, heavier_fields, blocked) do
    hidden = Enum.map_join(fields, "", &field/1)

    """
    <span class="split">
      <form method="post" action="#{action}" class="inline">
        #{hidden}
        <button type="submit"#{blocked}>#{label}</button>
      </form>
      <details class="more">
        <summary title="Read it all again">▾</summary>
        <form method="post" action="#{action}" class="inline">
          #{Enum.map_join(heavier_fields, "", &field/1)}
          <input type="hidden" name="force" value="1">
          <button type="submit" class="secondary"#{blocked}>#{heavier}</button>
        </form>
      </details>
    </span>
    """
  end

  defp field({name, value}), do: ~s(<input type="hidden" name="#{name}" value="#{escape(value)}">)

  # The same three cells on every row, empty or not: a row that gains a button
  # must not push the button on the next row somewhere else. Aiming at a control
  # that moves is how "press one, press another" turned into a chase.
  defp read_link(key, mirrored) do
    if mirrored > 0,
      do: ~s(<a class="read" href="/spaces/#{escape(key)}">Read</a>),
      else: ~s(<span class="read"></span>)
  end

  # What this space is doing, in the row's own words — the banner says "mirroring
  # space ds" while the row said "not mirrored yet", which is two answers to one
  # question. Queued is a state of its own: a button that has to be pressed twice
  # because nothing said the first press landed is a button people press twice.
  defp state_words(space, mirrored, run) do
    cond do
      mirroring?(space, run) -> "mirroring now"
      queued?(space, run) -> "in the queue"
      mirrored > 0 -> "#{mirrored} pages mirrored"
      true -> "not mirrored yet"
    end
  end

  defp queued?(space, run), do: mirroring?(space, run) and run.state == :queued

  defp mirroring?(space, %{state: state, label: label}) when state in [:running, :queued] do
    is_binary(label) and String.downcase(label) == String.downcase(space.key)
  end

  defp mirroring?(_space, _no_run), do: false

  # Stopping is per space because a bulk run is a queue of them: the row a person
  # is looking at is the one they want stopped, and "stop everything" throws away
  # the three they meant to keep.
  defp stop_form(key, _space, meta, blocked) do
    if MapSet.member?(Map.get(meta, :working, MapSet.new()), key) do
      """
      <form method="post" action="/__tool/stop" class="inline">
        <input type="hidden" name="space" value="#{escape(key)}">
        <button type="submit" class="secondary"#{blocked} title="Stops this space's run at its next page, and drops it from the queue">Stop</button>
      </form>
      """
    else
      ""
    end
  end

  defp forget_form(key, _space, meta, blocked) do
    if MapSet.member?(Map.get(meta, :held, MapSet.new()), key) do
      """
      <form method="post" action="/__tool/forget" class="inline">
        <input type="hidden" name="space" value="#{escape(key)}">
        <button type="submit" class="secondary"#{blocked} title="Stops mirroring it; what is here goes to the trash">Forget</button>
      </form>
      """
    else
      ""
    end
  end

  # Both are always here: the mirror is where the copy is read, and the run screen
  # is where a run is followed. A press does not take a person there — the way
  # there is this row of two links, which does not move.
  defp lead_actions do
    """
    <p class="actions">
      <a class="button primary" href="/">Open the mirror</a>
      <a class="button secondary" href="/__tool/mirror">Follow the run</a>
    </p>
    """
  end

  # The whole list, in one press, under the number the *server* counted from the
  # same list. The same control whether or not a run is going: behind a run it
  # queues, which is what the queue is for — the banner says what is running and
  # how many are waiting, so the button does not have to.
  #
  # The caret is the same second reading the rows carry: every page of every
  # space in the list, read again whether or not the site moved it.
  defp bulk(matching, blocked, query) do
    press =
      split(
        "/__tool/mirror",
        [{"q", query}],
        "Mirror all #{matching} #{noun(matching)}",
        "Re-read all #{matching} #{noun(matching)}",
        [{"q", query}],
        blocked
      )

    """
    <div id="all">#{press}</div>
    """
  end

  # What a press answered, on the line where the press is — never a page of its
  # own. "Already in the queue" is not an error to be handed to somebody in a new
  # dialog; it is a fact about the button they just pressed.
  defp notice(nil), do: ""
  defp notice(sentence), do: ~s(<p class="notice" role="status">#{escape(sentence)}</p>)

  defp noun(1), do: "space"
  defp noun(_count), do: "spaces"

  # What the secret belongs to: an application's client secret or a person's
  # token. The form asks for one of the two, and calling both a token is how a
  # saved client secret read like a token that had not been kept.
  # The field describes the secret of the way of signing in that is chosen here,
  # not the one already stored: switching an application's workspace to a browser
  # session has no cookie stored, and a form that said "leave this empty to keep
  # it" sent a save refused for a secret the person believed it had.
  defp secret_field_state(mode) do
    case Settings.secret(mode) do
      {:ok, _secret} ->
        {"", ~s( placeholder="Stored for this site — type to replace it"),
         "A #{secret_noun(mode)} is stored for this site. Leave this empty to keep it, or type a new one."}

      {:error, _none} ->
        {" required", "",
         "Stored in this machine's credential store, never in a file. A #{secret_noun(mode)} belongs to the site named above." <>
           other_way_note(mode)}
    end
  end

  # The secret already on this machine was saved for the mode recorded beside it,
  # and it is not used for another one. Saying so is the difference between a form
  # that asks again and a form that looks like it lost what it had.
  defp other_way_note(mode) do
    stored_mode = Settings.auth_mode()

    if mode != stored_mode and Settings.secret() != {:error, :not_found} do
      " The #{Settings.secret_noun(secret_kind(stored_mode))} stored here belongs to the other " <>
        "way of signing in, so this one needs its own."
    else
      ""
    end
  end

  defp secret_noun(mode), do: Settings.secret_noun(secret_kind(mode))

  defp secret_kind(mode), do: Settings.secret_kind(%{auth_mode: mode})

  # Where the list came from is the list's own business, not the settings': a
  # screen that named the configured site while showing the bundled sample's two
  # spaces is what a person had to ask about.
  defp spaces_lede(known, %{where: :sample}),
    do: "#{known} spaces in the bundled sample — this tool is not reading a site yet."

  defp spaces_lede(known, _meta),
    do: "#{known} spaces on #{escape(Settings.site() || "Confluence")}."

  @doc """
  Said when the tool cannot act: what is wrong, and the one screen that fixes it.

  The controls are left out rather than drawn disabled — a button that cannot
  work is a button that teaches people the tool is broken — and the sidebar
  stays, because the way out of a blocked state is navigation rather than an
  action.
  """
  @spec blocked(String.t()) :: String.t()
  def blocked(reason) do
    document(
      "Not yet",
      """
      <h1>Not yet</h1>
      <p class="lede">#{escape(reason)}</p>
      <p><a href="/__tool/setup">Open the connection</a></p>
      """,
      current: "/__tool/spaces"
    )
  end

  @doc "How the mirror is doing, in the words the run itself reports."
  @spec mirror(map()) :: String.t()
  def mirror(%{state: :running} = status) do
    document(
      "Mirroring #{status.label}",
      """
      <h1>Mirroring #{escape(status.label)}</h1>
      <p class="lede">#{status.done} pages read#{waiting(status)}</p>
      #{continue_actions("The run keeps going while you read.")}
      #{cancel_form()}
      """,
      current: "/__tool/mirror",
      refresh: true
    )
  end

  def mirror(%{state: :queued} = status) do
    document(
      "Waiting to mirror #{status.label}",
      """
      <h1>Next in line</h1>
      <p class="lede">#{waiting(status) |> String.trim_leading(" · ")}</p>
      <p class="note">The run starts as soon as the one in front of it finishes.</p>
      #{continue_actions("Whatever is mirrored already reads in the mirror.")}
      #{cancel_form()}
      """,
      current: "/__tool/mirror",
      refresh: true
    )
  end

  def mirror(%{state: :done} = status) do
    document(
      "Mirrored #{status.label}",
      """
      <h1>Done</h1>
      <p class="lede">#{escape(status.label)} is in the catalogue — #{status.done} pages read.</p>
      #{continue_actions("The pages are read in the mirror itself.")}
      #{sync_log_link()}
      """,
      current: "/__tool/mirror"
    )
  end

  def mirror(%{state: :cancelled} = status) do
    document(
      "Mirror stopped",
      """
      <h1>Stopped</h1>
      <p class="lede">#{escape(status.label || "The run")} was cancelled after #{status.done} pages.</p>
      #{continue_actions("What was read before the stop is in the catalogue and stays there.")}
      #{sync_log_link()}
      """,
      current: "/__tool/mirror"
    )
  end

  def mirror(%{state: :error} = status) do
    document(
      "Mirror stopped",
      """
      <h1>Mirror stopped</h1>
      <p class="lede">#{escape(status.label || "The run")} could not be finished.</p>
      <p class="error" role="alert">#{escape(describe_error(status.error))}</p>
      <p class="actions">
        <a class="button primary" href="/__tool/spaces">Choose spaces to try again</a>
        <a class="button secondary" href="/">Continue to the mirror</a>
      </p>
      #{sync_log_link()}
      """,
      current: "/__tool/mirror"
    )
  end

  # The one line above is the summary; the run's own log is where the detail is —
  # which pages, which calls, what failed. A person who opens "Follow the run" is
  # asking for that, so every settled state offers it rather than dead-ending in
  # a sentence.
  def mirror(_status) do
    document(
      "Nothing running",
      """
      <h1>Nothing is running</h1>
      <p class="actions"><a class="button primary" href="/__tool/spaces">Choose a space</a></p>
      #{sync_log_link()}
      """,
      current: "/__tool/mirror"
    )
  end

  # The one action offered once a run exists: read what was mirrored. Beside it,
  # and quieter, the way back to choosing more — a person who has mirrored
  # something usually wants to look at it, and a person who wants more should not
  # have to find it in a sidebar.
  # The one line above a settled run is the summary; the run's own log is where
  # the detail is — which pages, which calls, what failed. A person who opens
  # "Follow the run" is asking for that, so every settled state offers it rather
  # than dead-ending in a sentence.
  defp sync_log_link do
    """
    <p class="note">Every page, call and failure of this and earlier runs is in
    the <a href="/admin/jobs">sync log</a>; the mirror's own
    <a href="/admin">overview</a> says how fresh it is.</p>
    """
  end

  defp continue_actions(note) do
    """
    <p class="actions">
      <a class="button primary" href="/">Continue to the mirror</a>
      <a class="button secondary" href="/__tool/spaces">Choose more spaces</a>
    </p>
    <p class="note">#{escape(note)}</p>
    """
  end

  # Cancel is a plain form: it posts, the run stops at its next page, and the
  # page that comes back says what the run says. No script decides this.
  defp cancel_form do
    """
    <form method="post" action="/__tool/cancel">
      <button type="submit" class="secondary">Stop mirroring</button>
    </form>
    """
  end

  defp waiting(%{queued: 0}), do: ""
  defp waiting(%{queued: queued}), do: " · #{queued} more waiting"

  # A run in flight owns the screen's action: pressing again would only queue
  # behind it, and a button that appears to work while nothing moves is worse
  # than a sentence saying where the run is.
  @doc """
  An error term as the sentence the runtime already had.

  The screen printed `inspect/1`, which is how a mirror that died reported
  `error {"MFS", %Exqlite.Error{…}}` — true, and no use to anybody standing in
  front of a window with no console. Anything raised carries its own message; the
  tuples this tool passes around are unwrapped to reach it; a shape nobody
  anticipated still says something.
  """
  @spec describe_error(term()) :: String.t()
  def describe_error(%{__exception__: true} = error), do: Exception.message(error)

  def describe_error({%{__exception__: true} = error, _stacktrace}),
    do: Exception.message(error)

  def describe_error({tag, reason}) when tag in [:error, :exit], do: describe_error(reason)

  def describe_error({:unknown_space, key}) when is_binary(key),
    do: "the site has no space called #{key}"

  # A personal space is a request the sync deliberately refuses by default — see
  # `Sync.personal_spaces?/0`. Said here rather than as "no such space", because
  # the space exists and the answer is a decision.
  def describe_error({:personal_space, key}) when is_binary(key),
    do:
      "#{key} is somebody's personal space, and this mirror does not take one unless it is configured to (CM_SYNC_PERSONAL_SPACES=true)."

  # A start while the space list is being fetched has no key to act on yet. The
  # buttons are drawn disabled in that window; this is the answer for a tab that
  # was rendered before the fetch began.
  def describe_error(:already_queued),
    do:
      "Those spaces are already in the queue — nothing was added. " <>
        "The mirror reads one space at a time."

  def describe_error(:list_loading),
    do:
      "the space list is still being fetched. Nothing was started — press again once it is here."

  def describe_error({space_key, reason}) when is_binary(space_key),
    do: "in #{space_key}: #{describe_error(reason)}"

  def describe_error(reason) when is_binary(reason), do: reason

  # Everything else is the site's own answer, in one vocabulary shared with the
  # error a run records — so `{:unauthorized, "<html…>"}` reads as "the site
  # refused the token…", which is the sentence a person can act on.
  def describe_error(reason), do: ConfluencePhxMirror.Confluence.ErrorText.describe(reason)

  @doc """
  The archive screen: what is in hand, what is being built, and the press.

  A build takes minutes on a large catalogue, so the page follows it rather than
  blocking on it — the same bargain the mirror screen makes. Nothing here counts
  pages: the builder knows how many bytes are on disk, and that is what it says.
  """
  @spec export(:absent | {:building, map()} | {:ready, map()}, Path.t()) :: String.t()
  def export(:absent, _path) do
    document(
      "Export",
      """
      <h1>No copy yet</h1>
      <p class="lede">A copy is every space in this catalogue as HTML, Markdown and
      attachments — a folder that opens without this tool.</p>
      <form method="post" action="/__tool/export">
        <button type="submit">Build the archive</button>
      </form>
      """,
      current: "/__tool/export"
    )
  end

  def export({:building, %{bytes: bytes}}, _path) do
    document(
      "Preparing…",
      """
      <div class="spinner" role="status" aria-label="Preparing"></div>
      <h1>Preparing the archive</h1>
      <p class="lede">#{size(bytes)} written so far.</p>
      <p class="status">This page checks again every second. Nothing is lost if
      it takes a while.</p>
      """,
      current: "/__tool/export",
      refresh: true
    )
  end

  def export({:ready, %{bytes: bytes, at: at}}, path) do
    document(
      "Ready",
      """
      <h1>Ready</h1>
      <p class="lede">#{size(bytes)}, built #{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}.</p>
      <p><a href="/__tool/export/site.zip" download>Download the archive</a></p>
      <p class="status">It is also on disk: <code>#{escape(path)}</code></p>
      <form method="post" action="/__tool/export">
        <button type="submit">Build it again</button>
      </form>
      """,
      current: "/__tool/export"
    )
  end

  @doc """
  The mirror screen after a run: the copy this tool wrote is read in the
  mirror's own pages, so there is nothing here to rebuild.
  """
  @spec problem(term()) :: String.t()
  # Unreachable is the tool's most common failure, and the reason is the whole of
  # what a person has to go on: `{:unauthorized, "<html…>"}` on this screen was a
  # failure that named nothing and suggested nothing.
  def problem(reason) do
    document("Confluence could not be reached", """
    <h1>Confluence could not be reached</h1>
    <p class="lede">#{escape(Settings.site() || "The site")} could not be read.</p>
    <p class="error" role="alert">#{escape(describe_error(reason))}</p>
    <p class="actions">
      <a class="button primary" href="/__tool/setup">Open the connection</a>
      <a class="button secondary" href="/__tool/spaces">Try again</a>
    </p>
    """)
  end

  @doc """
  A start the tool refuses, in the words the reason needs.

  Not a redirect: a press that lands on a screen about some other run is a press
  that appears to have done nothing, which is the failure this whole page exists
  to avoid.
  """
  @spec refused(term()) :: String.t()
  def refused(reason) do
    document(
      "Not started",
      """
      <h1>Not started</h1>
      <p class="lede">#{escape(describe_error(reason))}</p>
      <p><a href="/__tool/spaces">Choose a space</a></p>
      """,
      current: "/__tool/spaces"
    )
  end

  @doc """
  A line saying a run is going, for the screen that started it.

  The screen it leaves you on follows the run rather than blocking on it: a
  mirror of a large space is an hour of waiting, and an hour of somebody's
  attention is not a thing to take. The line updates itself by asking `/status`;
  when the run ends the page reloads once, so the counts change with it.
  """
  @spec status_banner(map() | nil) :: String.t()
  def status_banner(%{state: :running} = status) do
    """
    <div class="run" data-run data-status-url="/__tool/status">
      <span class="dot" aria-hidden="true"></span>
      <span data-run-text>#{escape(run_text(status))}</span>
    </div>
    """
  end

  def status_banner(%{state: :queued} = status) do
    """
    <div class="run" data-run data-status-url="/__tool/status">
      <span class="dot" aria-hidden="true"></span>
      <span data-run-text>#{escape(run_text(status))}</span>
    </div>
    """
  end

  def status_banner(%{state: :error} = status) do
    """
    <div class="run error">
      <span data-run-text>Stopped: #{escape(status.label || "the run")}</span>
      <a href="/__tool/mirror">details</a>
    </div>
    """
  end

  # Idle is a line too, not nothing: a line that appears when a run starts and
  # disappears when it ends pushes everything under it up and down twice per run.
  def status_banner(_status), do: ~s(<div class="run quiet">Nothing is running.</div>)

  defp run_text(%{state: :queued} = status),
    do: "Waiting to mirror #{status.label}#{waiting(status)}"

  defp run_text(status),
    do: "Mirroring #{status.label} · #{status.done} pages read#{calls(status)}#{waiting(status)}"

  # What the run has cost the site so far. Absent on a status read before the
  # run started, and on a source that makes no calls (the demo snapshot).
  defp calls(%{calls: calls}) when is_integer(calls) and calls > 0, do: " · #{calls} calls"
  defp calls(_status), do: ""

  @doc """
  The one script the tool serves: the run banner's pulse.

  Served as a file rather than inlined, so there is one copy of it and the page
  can cache it. It only reads the status the server already reports; nothing on a
  screen is counted or decided here. A live filter used to live in this file, and
  it made the button count one list while the press submitted another — a number
  in the browser over a decision on the server.
  """
  @spec script() :: String.t()
  def script do
    ~S"""
    (function () {
      "use strict";

      // The run banner. Polls while it exists and stops when the run ends.
      // It writes one line of text and touches nothing else: a screen that
      // reloads itself is a screen whose controls move while a person aims.
      var banner = document.querySelector("[data-run]");
      if (!banner) return;

      var text = banner.querySelector("[data-run-text]");
      var finished = false;

      function waitingText(status) {
        return status.queued > 0 ? " · " + status.queued + " more waiting" : "";
      }

      function callsText(status) {
        return status.calls > 0 ? " · " + status.calls + " calls" : "";
      }

      function poll() {
        if (finished) return;

        fetch(banner.getAttribute("data-status-url"), { headers: { accept: "application/json" } })
          .then(function (response) { return response.json(); })
          .then(function (status) {
            if (!text) return;

            if (status.state === "running") {
              text.textContent = "Mirroring " + status.label + " · " + status.done +
                " pages read" + callsText(status) + waitingText(status);
            } else if (status.state === "queued") {
              text.textContent = "Waiting to mirror " + status.label + waitingText(status);
            } else if (status.state === "done") {
              // No reload: the counts in the rows are the server's and one press
              // brings them back, while a page that redraws itself moves every
              // button under a hand that is aiming at one.
              finished = true;
              text.textContent = "Finished " + status.label;
            } else if (status.state === "error") {
              finished = true;
              text.textContent = "Stopped: " + status.label;
            } else {
              finished = true;
              banner.remove();
            }
          })
          // A dropped poll keeps the last known text: saying "unknown" would be
          // worse than being a second out of date.
          .catch(function () {});
      }

      setInterval(poll, 2000);
    })();
    """
  end

  defp document(title, body, opts \\ []) do
    """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      #{if opts[:refresh], do: ~s(<meta http-equiv="refresh" content="1">), else: ""}
      <title>#{escape(title)}</title>
      <style>
        /* Typography first, because everything else is a decision on top of it.
           One system stack, a 16px base with a 1.6 line height, and a short scale
           (13 / 14 / 15 / 16 / 18 / 22 / 28px) so a screen has three sizes at
           most. Muted text is a colour with real contrast, never `opacity`: an
           opacity-muted label went to 3.4:1 in the light theme, which is the
           one thing a window read all day must not do. Prose stops at 66ch, and
           every number a person compares is tabular. */
        :root {
          color-scheme: light dark;
          --accent: #2f5fe0;
          --accent-ink: #fff;
          --accent-soft: rgba(47, 95, 224, .1);
          --line: rgba(127, 127, 127, .28);
          --muted: rgba(0, 0, 0, .68);
          --hover: rgba(127, 127, 127, .12);
          --danger: #b42318;
          --radius: .5rem;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --accent: #8aa8ff;
            --accent-ink: #10151f;
            --accent-soft: rgba(138, 168, 255, .16);
            --line: rgba(255, 255, 255, .18);
            --muted: rgba(255, 255, 255, .74);
            --hover: rgba(255, 255, 255, .08);
            --danger: #ff9b8f;
          }
        }
        * { box-sizing: border-box; }
        body {
          margin: 0; min-height: 100vh;
          display: grid; grid-template-columns: 16rem minmax(0, 1fr);
          font: 400 16px/1.6 system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
          background: Canvas; color: CanvasText;
          -webkit-font-smoothing: antialiased;
          text-rendering: optimizeLegibility;
        }
        /* The first-run form is one question, so it gets the whole window and
           no way out of itself. Every other screen is a place you work in. */
        body.plain { display: block; padding: 3rem 1rem; }
        body.plain main { max-width: 26rem; margin: 0 auto; }
        .sidebar {
          position: sticky; top: 0; align-self: start;
          height: 100vh; overflow-y: auto;
          padding: 1.5rem 1rem 2rem;
          border-right: 1px solid var(--line);
          font-size: .9375rem;
        }
        .brand { font-size: 1rem; font-weight: 650; letter-spacing: -0.015em; }
        .where {
          margin: .25rem 0 1.75rem; font-size: .8125rem; color: var(--muted);
          overflow-wrap: anywhere;
        }
        .section { margin: 0 0 1.5rem; }
        .section > span {
          display: block; margin: 0 0 .4rem; padding: 0 .5rem;
          font-size: .6875rem; font-weight: 600; color: var(--muted);
          text-transform: uppercase; letter-spacing: .09em;
        }
        .sidebar a {
          display: flex; align-items: center; min-height: 2.25rem;
          margin: 0 -.25rem; padding: .35rem .5rem;
          border-radius: .375rem; color: inherit; text-decoration: none;
          transition: background .12s ease;
        }
        .sidebar a:hover { background: var(--hover); }
        .sidebar a[aria-current="page"] {
          background: var(--accent-soft); color: var(--accent); font-weight: 600;
        }
        .sidebar a:focus-visible, .button:focus-visible, a:focus-visible {
          outline: 2px solid var(--accent); outline-offset: 2px;
        }
        main {
          padding: 2.5rem clamp(1rem, 4vw, 3rem) 4rem;
          max-width: 60rem; width: 100%;
        }
        @media (max-width: 720px) {
          /* The nav row is as tall as its links and the rest of the window goes
             to the screen: stretching both rows left an empty band under the
             nav that read as a broken page. */
          body { grid-template-columns: 1fr; grid-template-rows: auto 1fr; }
          .sidebar {
            position: sticky; height: auto; border-right: 0;
            border-bottom: 1px solid var(--line); padding: 1rem 1rem .75rem;
          }
          .where { margin-bottom: .75rem; }
          .section { display: inline-block; margin: 0 1rem .25rem 0; }
          .section > span { display: inline; margin-right: .4rem; padding: 0; }
          .sidebar a { display: inline-flex; margin: 0 .15rem .15rem 0; }
          main { padding: 1.5rem 1rem 3rem; }
        }
        h1 {
          font-size: 1.75rem; line-height: 1.2; font-weight: 650;
          letter-spacing: -0.02em; margin: 0 0 .5rem;
        }
        /* A second level exists for the one screen that has two regions: what is
           running, and what to choose for the next one. It is a size down from
           h1 and a step up from body, so it reads as a heading without
           competing with the page's own title. */
        h2 {
          font-size: 1.125rem; line-height: 1.3; font-weight: 650;
          letter-spacing: -0.01em; margin: 1.75rem 0 .35rem;
        }
        .lede, .note, .hint, p { max-width: 66ch; }
        .lede { margin: 0 0 1.5rem; font-size: 1.0625rem; color: var(--muted); }
        .note { margin: .5rem 0 0; font-size: .9375rem; color: var(--muted); }
        .hint { margin: 1rem 0 0; font-size: .875rem; color: var(--muted); }
        label { display: block; margin-bottom: 1.25rem; }
        label[hidden], span[hidden], small[hidden] { display: none; }
        label span {
          display: block; margin-bottom: .35rem;
          font-size: .9375rem; font-weight: 600;
        }
        input {
          width: 100%; min-height: 2.5rem; padding: .5rem .7rem;
          font: inherit; color: inherit;
          background: Field; border: 1px solid var(--line); border-radius: var(--radius);
          transition: border-color .15s ease, box-shadow .15s ease;
        }
        input:focus {
          outline: none; border-color: var(--accent);
          box-shadow: 0 0 0 3px var(--accent-soft);
        }
        small { display: block; margin-top: .4rem; font-size: .875rem; color: var(--muted); }
        button {
          min-height: 2.5rem; padding: .5rem 1.1rem;
          font: inherit; font-weight: 600; color: var(--accent-ink);
          background: var(--accent); border: 0; border-radius: var(--radius);
          cursor: pointer; transition: filter .15s ease, transform .05s ease;
        }
        button:hover { filter: brightness(.94); }
        button:active { transform: translateY(1px); }
        button:disabled { opacity: .55; cursor: not-allowed; }
        body.plain button { width: 100%; }
        .error {
          margin: 0 0 1.5rem; padding: .7rem .85rem; border-radius: var(--radius);
          background: color-mix(in srgb, var(--danger) 10%, transparent);
          border: 1px solid color-mix(in srgb, var(--danger) 40%, transparent);
          color: var(--danger); font-size: .9375rem;
        }
        dl { display: grid; grid-template-columns: auto 1fr; gap: .4rem 1.25rem;
             margin: 0 0 1.75rem; font-size: .9375rem; }
        dt { font-weight: 600; }
        dd { margin: 0; color: var(--muted); overflow-wrap: anywhere; }
        a { color: var(--accent); text-underline-offset: 2px; }
        /* One prominent action per screen, and it is the way forward: the run's
           own screen and the spaces screen both lead into the mirror. A link
           styled like the others in the sidebar is not a lead. */
        .actions { display: flex; flex-wrap: wrap; align-items: center; gap: .6rem;
                   margin: 0 0 .75rem; }
        .button {
          display: inline-flex; align-items: center; justify-content: center;
          min-height: 2.5rem; padding: .5rem 1.1rem;
          font: inherit; font-weight: 600; border-radius: var(--radius);
          border: 1px solid transparent; text-decoration: none; cursor: pointer;
          transition: background .15s ease, border-color .15s ease, filter .15s ease;
        }
        .button.primary { background: var(--accent); color: var(--accent-ink); }
        .button.primary:hover { filter: brightness(.94); }
        .button.secondary {
          background: transparent; color: var(--accent);
          border-color: color-mix(in srgb, var(--accent) 45%, transparent);
        }
        .button.secondary:hover { background: var(--accent-soft); }
        button.secondary {
          min-height: 2.125rem; padding: .35rem .85rem; font-size: .875rem;
          background: transparent; color: var(--accent);
          border: 1px solid color-mix(in srgb, var(--accent) 45%, transparent);
        }
        button.secondary:hover { background: var(--accent-soft); }
        /* The lead press: the mirror's own button, with the caret sharing its
           corner. `flex: 1` on the form keeps it as wide as the screen's lead,
           and the caret costs the width of one glyph. */
        #all { margin: 0 0 .5rem; }
        #all .split { display: flex; align-items: stretch; }
        #all .split > form { flex: 1 1 auto; }
        #all .split > form button { width: 100%; }
        form.inline { margin: 1.25rem 0 0; }
        form.inline button { min-height: 2.25rem; font-size: .9375rem; }
        a.next { font-size: .9375rem; white-space: nowrap; }
        /* "2 per second" is one sentence, so it is one line: a small number, the
           word between, and the unit. Two stacked fields read as two questions. */
        .pace { display: flex; align-items: center; gap: .5rem; }
        .pace input { width: 7rem; flex: 0 0 auto; text-align: right; }
        .pace .per { color: var(--muted); font-size: .9375rem; }
        .pace select { flex: 0 0 auto; width: auto; }
        form.filter { margin: 0 0 1rem; }
        form.filter input { width: 100%; }
        /* One row, four cells in the same place on every row: name, then the
           press, then Read, Stop, Forget — each holding its width even when it
           is empty. A layout that spread the buttons by `space-between` put the
           same button at a different x on every row, which is a control that
           moves while you aim at it. */
        ul.spaces { list-style: none; margin: 0; padding: 0; }
        ul.spaces li {
          display: grid;
          grid-template-columns: minmax(0, 1fr) 6.5rem 4.5rem 5rem 5.5rem;
          align-items: center; gap: .75rem;
          padding: .7rem .5rem;
          border-bottom: 1px solid var(--line);
          border-radius: .375rem;
          transition: background .12s ease;
        }
        ul.spaces li:first-child { border-top: 1px solid var(--line); }
        ul.spaces li:hover { background: var(--hover); }
        ul.spaces li[hidden] { display: none; }
        ul.spaces form { margin: 0; }
        ul.spaces form button { width: 100%; min-height: 2.25rem; font-size: .9375rem; }
        /* A press and its heavier reading share one cell: the caret is the width
           of a glyph, so no column grows and no button moves. The second form
           hangs under the caret, out of the layout, until it is asked for. */
        .split { display: flex; align-items: stretch; min-width: 0; }
        .split > form { flex: 1 1 auto; min-width: 0; }
        .split > details { position: relative; flex: 0 0 auto; }
        .split > details > summary {
          display: flex; align-items: center; justify-content: center;
          list-style: none; cursor: pointer; user-select: none;
          width: 1.35rem; min-height: 2.25rem; margin-left: -1px;
          border: 1px solid var(--line); border-left: 0;
          border-radius: 0 var(--radius) var(--radius) 0;
          color: var(--muted); font-size: .8125rem;
        }
        .split > details > summary::-webkit-details-marker { display: none; }
        .split > details > summary:hover { color: var(--accent); background: var(--hover); }
        .split > details > form {
          position: absolute; right: 0; top: calc(100% + .3rem); z-index: 30;
          width: 13rem; padding: .35rem;
          background: var(--panel, var(--bg)); border: 1px solid var(--line);
          border-radius: var(--radius); box-shadow: 0 .4rem 1rem #0002;
        }
        .split > details > form button { text-align: left; }
        ul.spaces .name { display: block; min-width: 0; }
        ul.spaces .name strong { font-weight: 600; }
        ul.spaces .name small {
          display: block; margin-top: .15rem; font-size: .875rem; color: var(--muted);
          font-variant-numeric: tabular-nums;
        }
        ul.spaces .read { display: block; text-align: center; font-size: .9375rem; font-weight: 600; }
        /* The library: one row per workspace, the open one marked rather than
           listed as a button that would do nothing. */
        ul.workspaces-list { list-style: none; margin: .75rem 0 0; padding: 0; }
        ul.workspaces-list li {
          display: flex; align-items: center; gap: 1rem; flex-wrap: wrap;
          padding: .7rem .5rem; border-top: 1px solid var(--line);
        }
        ul.workspaces-list li strong { flex: 0 0 auto; font-weight: 600; }
        ul.workspaces-list li small {
          flex: 1 1 14rem; margin: 0; font-size: .875rem; color: var(--muted);
          overflow-wrap: anywhere;
        }
        ul.workspaces-list form.inline { margin: 0; }
        ul.workspaces-list .current {
          padding: .15rem .5rem; border-radius: 999px;
          background: var(--accent-soft); color: var(--accent);
          font-size: .8125rem; font-weight: 600;
        }
        .notice {
          max-width: 66ch; margin: 1rem 0 1.5rem; padding: .8rem 1rem;
          border: 1px solid var(--line); border-radius: var(--radius);
          background: var(--hover); font-size: .9375rem;
        }
        .notice form.inline { margin: .75rem 0 0; }
        /* A run in progress says so where the decision is: a dot, the words the
           run reports, and the way to it. */
        .run {
          display: flex; align-items: center; gap: .6rem; flex-wrap: wrap;
          margin: 0 0 1rem; padding: .6rem .8rem;
          border: 1px solid var(--line); border-radius: var(--radius);
          background: var(--hover); font-size: .9375rem;
        }
        .run.error { color: var(--danger); border-color: color-mix(in srgb, var(--danger) 40%, transparent); }
        .dot {
          width: .5rem; height: .5rem; border-radius: 50%;
          background: var(--accent); animation: pulse 1.6s ease-in-out infinite;
        }
        .run.error .dot { background: var(--danger); animation: none; }
        @keyframes pulse { 50% { opacity: .35; } }
        .status { margin: 2.5rem 0 0; font-size: .875rem; color: var(--muted); }
        .spinner {
          width: 1.25rem; height: 1.25rem; margin: 0 0 1rem;
          border: 2px solid var(--line); border-top-color: var(--accent);
          border-radius: 50%; animation: spin .8s linear infinite;
        }
        @keyframes spin { to { transform: rotate(360deg); } }
        @media (prefers-reduced-motion: reduce) {
          * { transition: none !important; animation: none !important; }
          .spinner { animation-duration: 3s !important; }
        }
      </style>
    </head>
    <body#{if opts[:nav] == false, do: ~s( class="plain"), else: ""}>
    #{if opts[:nav] == false, do: "", else: sidebar(opts[:current])}<main>
    #{if opts[:status], do: ~s(<p class="status" role="status">#{escape(opts[:status])}</p>), else: ""}
    #{body}
    </main>
    #{if opts[:script], do: ~s(<script defer src="/__tool/assets/app.js"></script>), else: ""}
    #{painted()}
    </body>
    </html>
    """
  end

  # The one line that says what a window can see. It is here, in the shell every
  # tool page is built from, because the claim is about the document and not about
  # any one screen: the window is the only thing that runs a page's script, so
  # this is the difference between "the server served HTML" and "somebody is
  # looking at it" (see `ConfluencePhxMirror.Desktop.Web.Paint`).
  #
  # It reports the *live document*, not the markup the server sent. A path alone
  # would let a window that drew an empty page pass — `/` is the setup form on a
  # fresh workspace and the mirror's home on a configured one — so the boxes a
  # person types into, the heading above them and the word on the button are what
  # is read here, from the DOM that the webview built.
  #
  # Visible box, not every input: a page keeps hidden fields for its own script,
  # and counting those would let a screen with nothing to type into pass.
  defp painted do
    ~S"""
    <script>
    (function () {
      function label(el) { return el.name || el.id || el.type; }

      var fields = Array.prototype.slice
        .call(document.querySelectorAll("input, select, textarea"))
        .filter(function (el) { return el.getClientRects().length > 0; })
        .map(label);

      function reading(selector) {
        var found = document.querySelector(selector);
        return found ? found.textContent.trim() : "";
      }

      var query = "path=" + encodeURIComponent(location.pathname) +
        "&title=" + encodeURIComponent(document.title || "") +
        "&heading=" + encodeURIComponent(reading("h1")) +
        "&fields=" + encodeURIComponent(fields.join(",")) +
        "&button=" + encodeURIComponent(reading("button"));

      fetch("/__tool/painted?" + query, { method: "POST" });
    })();
    </script>
    """
  end

  defp escape(value) when is_binary(value), do: Plug.HTML.html_escape(value) |> to_string()

  # The bar that stays put. A window with no address bar has only the links it
  # renders, and a row of them above the content vanishes as soon as the content
  # scrolls — which is what a person scrolling two hundred spaces found. So the
  # destinations live in a sidebar that does not move, the screen you are on is
  # marked, and the workspace it belongs to is named at the top.
  defp sidebar(current) do
    """
    <aside class="sidebar">
      <div class="brand">Confluence export</div>
      <div class="where">#{escape(Settings.site() || "not connected to a site yet")}</div>

      <div class="section">
        <span>This tool</span>
        #{entry("/__tool", "Overview", current)}
        #{entry("/__tool/setup", "Connection", current)}
      </div>

      <div class="section">
        <span>Mirror</span>
        #{entry("/__tool/spaces", "Spaces", current)}
        #{entry("/__tool/export", "Export", current)}
      </div>

      <div class="section">
        <span>Read</span>
        #{entry("/", "The mirror", current)}
        #{entry("/admin", "Administration", current)}
      </div>
    </aside>
    """
  end

  defp entry(href, label, href) do
    ~s(<a href="#{href}" aria-current="page">#{label}</a>)
  end

  defp entry(href, label, _current), do: ~s(<a href="#{href}">#{label}</a>)

  # Bytes as a person reads them. Kilobyte and megabyte because that is what a
  # browser's download shelf says, so the two agree.
  defp size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp size(bytes) when bytes < 1024 * 1024, do: "#{round(bytes / 1024)} kB"
  defp size(bytes), do: "#{Float.round(bytes / 1024 / 1024, 1)} MB"
end
