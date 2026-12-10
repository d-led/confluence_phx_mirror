defmodule ConfluencePhxMirror.Desktop.Settings do
  @moduledoc """
  What the tool remembers about a workspace, and as whom it signs in.

  A workspace is one folder and one Confluence site: the folder holds the
  catalogue and the attachments, and the settings file inside it records which
  site that is and which account it signs in as. The secret is not in the file,
  and belongs to the OS credential store under a key that carries the site (see
  `ConfluencePhxMirror.Desktop.Credentials`).

  Which folders exist, and which one is open, is the *library's* business —
  `ConfluencePhxMirror.Desktop.Workspaces`. This module is the open workspace:
  the form saves into it, the client reads its address, and opening another one
  is `switch/1`.

  None of this is configuration. `config/*.exs` is read before the application
  starts and before there is anyone to ask; everything here is read at boot from
  files in the OS's per-user directory, which is how an app finds what it was
  told.
  """

  require Logger

  alias ConfluencePhxMirror.Blobs.LocalStore
  alias ConfluencePhxMirror.Confluence.{DcHttpSource, HttpSource}
  alias ConfluencePhxMirror.Desktop.{Credentials, Workspaces}
  alias ConfluencePhxMirror.Sites

  @app :confluence_phx_mirror

  # The prefix of every credential-store account. The account itself is the
  # prefix *and the site* — see `account/1`.
  @account "workspace"

  # What the account was before it carried the site: one entry for the whole
  # machine, holding the token of whatever site happened to be configured. Only
  # `adopt_legacy_secret/0` reads it, once, to move the token to that site.
  @legacy_account "workspace"

  # A pace is "N per unit" — the two the form draws on one line, and the seconds
  # each unit is worth. Two numbers and a word, not a rate: "60 per minute" is
  # what an operator says, and a bucket of requests a second is what the limiter
  # counts in.
  @rate_units ~w(second minute hour)
  @rate_seconds %{"second" => 1, "minute" => 60, "hour" => 3600}
  @rate_default %{requests: 2, per: "second"}

  @doc """
  The credential-store account a token for `site` belongs to.

  A machine is not a site. The same window can be pointed at another URL, and a
  token for `acme.atlassian.net` must never be the token *found* for, or sent
  to, whatever address is in the form next — so the account carries the site,
  normalised (`https://X/wiki/` and `https://x/wiki` are one site, see
  `ConfluencePhxMirror.SiteUrl`). A token is then only ever found for the
  address it was stored for: a changed site needs a token of its own, which is
  the refusal that stops one site's secret from reaching another.

  The account is also what a person sees in Keychain Access, which is why it is
  the address and not a hash of it.
  """
  @spec account(String.t() | nil) :: String.t() | nil
  def account(site) do
    case ConfluencePhxMirror.SiteUrl.normalize(site) do
      nil -> nil
      url -> @account <> ":" <> url
    end
  end

  @doc """
  Moves a token stored under the old constant account to the site it was for.

  Before the account carried the site, the machine held one token: the one for
  the site configured at the time, which is the site the settings file names.
  It is filed under that site now and the old entry is deleted — once, at boot,
  and only when a site is known. Nothing else can inherit it, and a machine that
  never had one pays a single `fetch/1` for the answer.
  """
  @spec adopt_legacy_secret() :: :ok
  def adopt_legacy_secret do
    with site when is_binary(site) <- site(),
         id when is_binary(id) <- account(site),
         {:ok, secret} <- Credentials.fetch(@legacy_account) do
      case Credentials.put(id, secret) do
        :ok -> Credentials.delete(@legacy_account)
        {:error, _refused} -> :ok
      end

      :ok
    else
      _no_site_or_no_legacy_token -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Where
  # ---------------------------------------------------------------------------

  @doc """
  The folder this workspace is kept in.

  The open workspace's folder in the library — see `ConfluencePhxMirror.Desktop.
  Workspaces`. Several sites on one machine are several folders, and this is the
  one the window is looking at.
  """
  @spec root() :: Path.t()
  def root, do: Workspaces.root()

  @doc "The folder every workspace lives in."
  @spec default_root() :: Path.t()
  def default_root, do: Workspaces.home()

  @doc "The slug of the open workspace, or `nil` before one is recorded."
  @spec workspace() :: String.t() | nil
  def workspace, do: Workspaces.current()

  @doc """
  The file that records which site this workspace mirrors, and as whom.

  Beside the catalogue it describes: the library's own record
  (`workspaces.json`) says *which folders exist*, and this says what *this*
  folder mirrors. A folder copied to another machine therefore still knows what
  it is, which is what makes a workspace a folder rather than a row in a hidden
  file.
  """
  @spec file() :: Path.t()
  def file, do: Workspaces.settings_file(root())

  @doc "The catalogue."
  @spec database() :: Path.t()
  def database, do: Path.join(root(), "catalogue.db")

  @doc "The attachments."
  @spec blobs() :: Path.t()
  def blobs, do: Path.join(root(), "blobs")

  @doc """
  The port the window's server prefers, overridable without a rebuild.

  `CONFLUENCE_EXPORT_PORT` first — a script or a service names it — then the
  `port` key in `settings.json`, which is what a person who double-clicks the app
  can change, because a window has no shell to export anything from. Anything
  that is not a port number is logged and ignored: refusing to start over a typo
  would take the tool away from the one person who could fix it.

  A fixed number is the point. The MCP endpoint is a URL an assistant is pointed
  at once, and an ephemeral port means re-pointing it at every launch.
  """
  @spec port() :: :inet.port_number()
  def port do
    Enum.find_value(
      [from_env("CONFLUENCE_EXPORT_PORT"), Workspaces.port(), read()["port"]],
      default_port(),
      &to_port/1
    )
  end

  @doc """
  The port used when neither the environment nor the settings file names one.

  43_100 rather than a round number: 4_000 is a server someone started by hand
  and 42_800 is the neighbouring Monty tool, and a fixed port that collides is
  the one thing this was meant to avoid.
  """
  @spec default_port() :: :inet.port_number()
  def default_port, do: 43_100

  defp to_port(nil), do: nil
  defp to_port(port) when is_integer(port) and port > 0 and port < 65_536, do: port

  defp to_port(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {port, ""} -> to_port(port)
      _not_a_port -> not_a_port(value)
    end
  end

  defp to_port(value), do: not_a_port(value)

  defp not_a_port(value) do
    Logger.warning("ignoring #{inspect(value)} as a port; using #{default_port()}")
    nil
  end

  # ---------------------------------------------------------------------------
  # What it mirrors
  # ---------------------------------------------------------------------------

  @doc """
  The site this workspace mirrors, as a URL, or `nil`.

  Only what this tool recorded. The environment is not consulted: it is not
  something a person typed into this window, it is not what the window can
  change, and a `CM_CONFLUENCE_SITE` in a shell makes the form that would have
  saved a site unreachable — which is how a workspace ends up configured ten
  times and remembering none of it. What the environment says is a *suggestion*
  for that form (`suggested_site/0`), not an answer to this question.
  """
  @spec site() :: String.t() | nil
  def site, do: read()["site"]

  @doc "The account it signs in as, or `nil` for a bearer token."
  @spec email() :: String.t() | nil
  def email, do: read()["email"]

  @doc """
  Which edition of Confluence this workspace mirrors: `"cloud"` or
  `"data_center"`.

  The two are read by two clients, and the difference is not a detail a client
  can discover for itself — a Data Center install serves its REST root from its
  own address rather than under `/wiki`, and signs in with a personal access
  token instead of an Atlassian account. So the person who typed the address
  says which it is, once, and the tool keeps it beside the address.

  A workspace recorded before the choice existed has no field, and is Cloud: that
  is what the tool was. So is anything else: there are two editions, and a value
  naming neither cannot mean a third.
  """
  @spec edition() :: String.t()
  def edition, do: edition(read()["edition"])

  @doc "The edition a recorded value names; anything but Data Center is Cloud."
  @spec edition(term()) :: String.t()
  def edition("data_center"), do: "data_center"
  def edition(_cloud), do: "cloud"

  @doc "The client module this workspace reads through, chosen by its edition."
  @spec source_module() :: module()
  def source_module, do: source_module(edition())

  @doc "The client module an edition reads through."
  @spec source_module(String.t()) :: module()
  def source_module("data_center"), do: DcHttpSource
  def source_module(_cloud), do: HttpSource

  @doc "The edition a first-run form offers, from `CM_CONFLUENCE_EDITION`."
  @spec suggested_edition() :: String.t() | nil
  def suggested_edition do
    case from_env("CM_CONFLUENCE_EDITION") do
      nil -> nil
      value -> edition(String.downcase(value))
    end
  end

  @doc """
  The site a first-run form offers, from `CM_CONFLUENCE_SITE`. `nil` when the
  environment says nothing.

  A suggestion, not an answer: it fills the field so a machine that was
  provisioned does not have its URL typed by hand, and no more. The workspace is
  configured when the form is saved — which is also when the value starts to
  survive a restart.
  """
  @spec suggested_site() :: String.t() | nil
  def suggested_site, do: from_env("CM_CONFLUENCE_SITE")

  @doc "The account a first-run form offers, from `CM_ATL_EMAIL`."
  @spec suggested_email() :: String.t() | nil
  def suggested_email, do: from_env("CM_ATL_EMAIL")

  @doc "The token, from the credential store, or the environment's when there is none."
  @spec secret() :: {:ok, String.t()} | {:error, :not_found}
  def secret, do: secret_for(site(), auth_mode())

  @doc """
  The secret stored for a way of signing in, whether or not it is the one in force.

  Switching how a workspace signs in is a change of secret: an application's
  client secret is not a session cookie, and neither is the personal token
  beside them. The form asks this of the mode being saved — asked of the stored
  mode it said "a secret is stored for this site" over a field that the save
  would then refuse, which is how "switch to JSESSIONID" came back with a
  complaint about a token.
  """
  @spec secret(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def secret(mode) when is_binary(mode), do: secret_for(site(), mode)

  @doc """
  Whether a token is already available — in the credential store, or in
  `CM_ATL_TOKEN`.

  The form asks for a token only when this is false: asking for one the machine
  already has is how a form teaches people to paste secrets into pages.
  """
  @spec secret_available?() :: boolean()
  def secret_available?, do: secret() != {:error, :not_found}

  @doc """
  Whether this workspace can be used to reach Confluence yet.

  `:ready`, or `{:needs, missing}` naming what is absent — so the screen that
  asks for it can ask for the right thing instead of a form that rejects a
  submission it could have prevented.
  """
  @spec readiness() :: :ready | {:needs, [atom()]}
  def readiness do
    case missing() do
      [] -> :ready
      missing -> {:needs, missing}
    end
  end

  @doc "Whether this workspace can be used to reach Confluence yet."
  @spec configured?() :: boolean()
  def configured?, do: readiness() == :ready

  # Asking whether a workspace is ready must not be the thing that creates it,
  # so this only reads.
  defp missing do
    []
    |> require_site()
    |> require_secret()
  end

  defp require_site(acc) do
    if blank(site()), do: acc, else: acc ++ [:site]
  end

  defp require_secret(acc) do
    case secret() do
      {:ok, _secret} -> acc
      {:error, _reason} -> acc ++ [:secret]
    end
  end

  # The secret this workspace signs in with, filed under the account that
  # matches *how* it signs in: an application's client secret lives under
  # `<site>:oauth`, a personal token under `<site>`. Asking for the personal
  # token's account in client-credentials mode is how a saved client secret read
  # as "no secret" — the form said the field was required, and the tool called a
  # configured workspace unconfigured, so "Save and continue" went nowhere.
  defp stored_secret(site, mode) do
    case secret_account_for(site, mode) do
      nil -> {:error, :not_found}
      id -> Credentials.fetch(id)
    end
  end

  # An application's secret is filed under the application's account; a session
  # cookie and a personal token are the site's own. Which one is being asked for
  # is the mode, never the shape of the string.
  defp secret_account_for(site, "client_credentials"), do: oauth_account(site)
  defp secret_account_for(site, _token_or_cookie), do: account(site)

  defp secret_for(site, mode) do
    case stored_secret(site, mode) do
      {:ok, secret} -> {:ok, secret}
      {:error, _none} -> env_secret(site, mode)
    end
  end

  # A token in the environment is the token of the site in the environment. It
  # arrives with `CM_CONFLUENCE_SITE` and belongs to that address; honouring it
  # for whatever address a form holds would send a provisioned secret to a site
  # nobody provisioned, which is the whole of what keying by site prevents.
  # It is a personal token, so it is never offered for an application's secret
  # or a session cookie.
  defp env_secret(site, mode) do
    with true <- mode in ["token", "cookie"],
         env_site when is_binary(env_site) <- suggested_site(),
         true <- ConfluencePhxMirror.SiteUrl.same?(site, env_site),
         token when is_binary(token) <- from_env("CM_ATL_TOKEN") do
      {:ok, token}
    else
      _not_this_site_or_mode -> {:error, :not_found}
    end
  end

  defp from_env(name) do
    case System.get_env(name) do
      nil -> nil
      value -> blank(value)
    end
  end

  @doc """
  Saves what identifies the site: its URL, the account and the folder.

  None of these is a secret, so all of them live here. An empty `email` means
  the token is used as a bearer token, which is how Confluence Server/DC
  personal access tokens work; with an email it is an Atlassian API token.

  A folder that changed while the tool is running reopens the catalogue there:
  the repository reads its path once, when it starts.
  """
  @spec store(map()) :: :ok | {:error, term()}
  def store(attrs) when is_map(attrs) do
    with {:ok, site} <- validate_site(attrs),
         before = root(),
         {:ok, _entry} <- Workspaces.place(site, attrs) do
      update(fn settings ->
        settings
        |> Map.put("site", site)
        |> Map.put("edition", edition(attrs[:edition] || attrs["edition"]))
        |> Map.put("email", blank(attrs[:email] || attrs["email"]))
        |> put_auth(attrs)
        |> put_rate(attrs)
      end)

      apply_runtime_config()

      # The folder first: `apply_credentials/0` ends by asking whether the folder
      # belongs to the site in force, and a folder that changed has to be open
      # before that question can be answered about it.
      if root() != before, do: reopen()

      apply_credentials()
      :ok
    end
  end

  @doc """
  Opens another workspace: the one thing a mirror of several sites needs.

  A workspace is a catalogue and a site, and every process that reads them has
  read them once — the repo its database path, the totals their version, the
  settings their rows. So opening another folder is not an assign: the catalogue
  is reopened, and every answer that was about the previous one is dropped.
  """
  @spec switch(String.t()) :: :ok | {:error, :unknown_workspace}
  def switch(slug) do
    before = root()

    with {:ok, _entry} <- Workspaces.switch(slug) do
      apply_runtime_config()

      if root() != before do
        reopen()
        apply_credentials()
        ConfluencePhxMirror.Desktop.TokenKeeper.refresh()
        ConfluencePhxMirror.Desktop.Health.clear()
        ConfluencePhxMirror.Desktop.Spaces.refresh()
      end

      :ok
    end
  end

  # A different folder is a different schema, a different site and a different set
  # of rows — so the connection, the answers held in memory, and the caches that
  # were about the old catalogue all go.
  #
  # The order is the whole of this function. `prepare/1` sets aside a catalogue an
  # earlier build wrote by renaming it, which cannot happen under an open file, so
  # it comes before the connection opens; `migrate/0` runs through the connection,
  # so it comes after. This was once written the other way round — migrate while
  # the repo was down — and the tool that came back had no database at all: every
  # screen an error, Oban retrying for ever.
  defp reopen do
    # The order is the whole of this function. The job runner writes to the
    # catalogue on a timer and goes first; `prepare/1` sets aside a catalogue an
    # earlier build wrote by renaming it, which cannot happen under an open file,
    # so the connection is closed and opened around it; and `migrate/0` runs
    # through the connection, so it comes after the connection is back. This was
    # once written the other way round — migrate while the repo was down — and the
    # tool that came back had no database at all: every screen an error, Oban
    # retrying for ever.
    stop_catalogue()
    ConfluencePhxMirror.Desktop.Setup.prepare(database())
    start_child(ConfluencePhxMirror.Repo)
    ConfluencePhxMirror.Desktop.Setup.migrate()
    start_child(Oban)
    forget_answers()
  end

  @doc """
  Moves a workspace out of the library folder into a folder of its own.

  The connection is closed first and reopened after: SQLite has the old file open,
  and a rename under an open connection leaves the tool writing to a file nobody
  can see. Nothing is copied — every item is renamed inside the one directory — so
  a failure half way leaves the files that moved where they moved and the record
  pointing at neither, which is why the record is written last.
  """
  @spec separate(String.t()) :: :ok | {:error, term()}
  def separate(slug) do
    stop_catalogue()

    case Workspaces.move(slug) do
      {:ok, _workspace} ->
        apply_runtime_config()
        reopen()
        apply_credentials()
        ConfluencePhxMirror.Desktop.TokenKeeper.refresh()
        ConfluencePhxMirror.Desktop.Health.clear()
        ConfluencePhxMirror.Desktop.Spaces.refresh()
        :ok

      {:error, reason} ->
        # Nothing was renamed, so the catalogue is where it was: the connection
        # goes back to it, and the screen says why the move did not happen.
        start_child(ConfluencePhxMirror.Repo)
        start_child(Oban)
        {:error, reason}
    end
  end

  # Everything that writes to the catalogue, out of the way for a rename: the job
  # runner first (it writes on a timer), then the connection — which is what has
  # the file open, and a rename under an open SQLite file leaves the tool writing
  # to a file nobody can see. Two children and a few milliseconds; a job runner
  # left running against a closed database spends them logging an error a second.
  defp stop_catalogue do
    stop_child(Oban)
    stop_child(ConfluencePhxMirror.Repo)
  end

  # What was true of the previous catalogue. Counters are keyed by content
  # version and would answer the old numbers for a new file; the settings tables
  # are different rows; and the space directory is the *site's* list, which is
  # exactly what changed.
  defp forget_answers do
    ConfluencePhxMirror.Mirror.forget_totals()
    ConfluencePhxMirror.SiteSettings.forget()
    ConfluencePhxMirror.Settings.forget()
    ConfluencePhxMirror.SiteSettings.load()
    ConfluencePhxMirror.Settings.reload()
  end

  @doc """
  Reopens the catalogue in the folder in force now.

  A repo reads its `:database` once, when it starts; this is how another
  workspace takes effect without restarting the tool.
  """
  @spec restart_repo() :: {:ok, pid()} | {:error, term()}
  def restart_repo do
    with :ok <- stop_child(ConfluencePhxMirror.Repo),
         do: start_child(ConfluencePhxMirror.Repo)
  end

  defp supervisor, do: ConfluencePhxMirror.Desktop.Supervisor

  # "That child is not started" is a state, not a failure, for a caller that took
  # it down itself — which is what a move does before it renames the file.
  defp stop_child(id) do
    case Supervisor.terminate_child(supervisor(), id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end

  # A child that does not come back is a tool that looks fine and cannot mirror,
  # so it is said in the log rather than swallowed.
  defp start_child(id) do
    case Supervisor.restart_child(supervisor(), id) do
      {:ok, pid} ->
        {:ok, pid}

      {:ok, pid, _info} ->
        {:ok, pid}

      other ->
        Logger.error("could not restart #{inspect(id)}: #{inspect(other)}")
        other
    end
  end

  @doc """
  First run, and every later change to the connection: a URL, an account and its
  secret, in one call.

  This is the whole of what the UI needs before the tool can sync. The folder —
  and the attachments folder under it — is created here rather than when the
  first page is written, so a credential with nowhere to put the catalogue fails
  at the moment somebody pressed the button instead of three minutes later.
  """
  @spec configure(map()) :: :ok | {:error, term()}
  def configure(attrs) when is_map(attrs) do
    # The site first: a token is stored for a site, so the site being saved is
    # the one whose token this is — not the one that was configured before it.
    with {:ok, site} <- validate_site(attrs),
         {:ok, secret} <- secret(attrs, secret_account(attrs, site)),
         :ok <- store(attrs),
         :ok <- ensure_root(),
         :ok <- store_secret(secret_account(attrs, site), secret) do
      # The token reaches the credential store only here, so the client has to be
      # told again: `store/1` applied the configuration while the previous secret
      # was still the only one available, and a connection holding last week's
      # token fails exactly like one holding none.
      apply_runtime_config()
      apply_credentials()

      # An application's token has an hour to live, so the keeper is told to look
      # again — this is the moment the credentials it needs were just stored.
      ConfluencePhxMirror.Desktop.TokenKeeper.refresh()

      # Whatever the site said before, it was said to the credentials that are
      # now replaced.
      ConfluencePhxMirror.Desktop.Health.clear()

      # And the space list is asked again. It is fetched at boot and kept, so on a
      # fresh machine it holds the failure of asking without a token — or, worse,
      # the two spaces of the bundled demo the tool started on. Either one is a
      # screen that shows the wrong site until something asks again, and saving
      # the connection is exactly the moment to ask.
      ConfluencePhxMirror.Desktop.Spaces.refresh()
    end
  end

  @doc """
  Who the site says this connection signs in as — asked, not saved.

  The connection form's *Test connection*: a token that was revoked, an address
  that is not a Confluence, an application whose provider refuses. Each of them
  is one answer, and the moment to hear it is before the fields are stored
  rather than on the first sync of the next morning.

  Nothing is written here: the address and the credential go to the client for
  the length of this call (`probe/1` on the client), so a sync running beside the
  form keeps sending what it was already sending. The credential is the one typed
  into the form, or — for a blank field, exactly as *Save and continue* reads it
  — the one stored for this address and this way of signing in.
  """
  @spec probe(map()) :: {:ok, map()} | {:error, term()}
  def probe(attrs) when is_map(attrs) do
    with {:ok, site} <- validate_site(attrs),
         {:ok, secret} <- secret(attrs, secret_account(attrs, site)),
         {:ok, credential} <- probe_credential(attrs, secret) do
      edition = edition(attrs[:edition] || attrs["edition"])

      source_module(edition).probe([base_url: site] ++ credential)
    end
  end

  # The header the client will send, as settings rather than as a secret put
  # where every other request would find it.
  defp probe_credential(attrs, secret) do
    case blank(attrs[:auth_mode] || attrs["auth_mode"]) do
      "client_credentials" ->
        with {:ok, %{token: token}} <-
               ConfluencePhxMirror.Auth.ClientCredentials.fetch(client_settings(attrs), secret) do
          {:ok, [api_token: token]}
        end

      "cookie" ->
        {:ok, [cookie: secret]}

      _token ->
        {:ok, [api_token: secret] ++ probe_email(attrs)}
    end
  end

  # A Cloud token is an account's API token and needs the account beside it; a
  # Data Center personal access token has no account, so it is not offered one.
  defp probe_email(attrs) do
    case edition(attrs[:edition] || attrs["edition"]) do
      "data_center" -> []
      _cloud -> [email: blank(attrs[:email] || attrs["email"])]
    end
  end

  # A credential store that refuses is a thing a person can fix — a locked login
  # keychain, a machine where the tool was never given access — and a refused
  # write is not a reason to take the window down with a `MatchError`. The site
  # and folder are already saved by now, so the answer says what did land and
  # what did not.
  # The application's own description, and never its secret: the secret goes to
  # the credential store, filed under the site *and* the way it is used.
  defp put_auth(settings, attrs) do
    case blank(attrs[:auth_mode] || attrs["auth_mode"]) do
      nil ->
        settings

      mode ->
        Map.put(settings, "auth", %{
          "mode" => if(mode in ["client_credentials", "cookie"], do: mode, else: "token"),
          # Where the tokens come from: the provider's issuer (its OpenID document
          # names the endpoint), or the endpoint itself when the provider
          # publishes none. Neither is specific to a vendor.
          "issuer" => blank(attrs[:issuer] || attrs["issuer"]),
          "token_url" => blank(attrs[:token_url] || attrs["token_url"]),
          "client_id" => blank(attrs[:client_id] || attrs["client_id"]),
          "scope" => blank(attrs[:scope] || attrs["scope"])
        })
    end
  end

  # A pace the form did not send is the pace this workspace already has: the two
  # fields are drawn for Data Center, and a Cloud workspace must not lose a
  # number it never showed.
  defp put_rate(settings, attrs) do
    with requests when not is_nil(requests) <-
           blank(attrs[:rate_requests] || attrs["rate_requests"]) do
      per = blank(attrs[:rate_per] || attrs["rate_per"])

      Map.put(settings, "rate", %{
        "requests" => count(requests),
        "per" => if(per in @rate_units, do: per, else: "second")
      })
    else
      _not_sent -> settings
    end
  end

  # Nine digits is what the form allows, and a count outside it is the default
  # rather than a reason to refuse the whole connection: the site and the token
  # are what a person came to save.
  defp count(value) do
    case Integer.parse(to_string(value)) do
      {number, ""} when number in 1..999_999_999 -> number
      _not_a_count -> @rate_default.requests
    end
  end

  defp client_mode?(attrs),
    do: blank(attrs[:auth_mode] || attrs["auth_mode"]) == "client_credentials"

  # Where this connection's secret is filed: an application's secret and a
  # personal token for one site are two different secrets and never each other.
  defp secret_account(attrs, site) do
    if client_mode?(attrs), do: oauth_account(site), else: account(site)
  end

  defp store_secret(account, secret) do
    case Credentials.put(account, secret) do
      :ok -> :ok
      {:error, reason} -> {:error, {:secret_not_stored, reason}}
    end
  end

  @doc "Whether this install has been set up: whether a site has been recorded."
  @spec first_run?() :: boolean()
  def first_run?, do: is_nil(blank(site()))

  @doc "Creates the workspace folder and the attachments folder under it."
  @spec ensure_root() :: :ok | {:error, term()}
  def ensure_root do
    with :ok <- create(root()), do: create(blobs())
  end

  @doc "Forgets everything about this workspace, including its secret."
  @spec forget() :: :ok
  def forget do
    # Both accounts: a site may have been reached with a personal token and with
    # an application's credentials, and forgetting the workspace is not a
    # reason to leave one of the two secrets in the login keychain.
    for id <- [account(site()), oauth_account(site())], is_binary(id), do: Credentials.delete(id)

    File.rm(file())
    :ok
  end

  # ---------------------------------------------------------------------------
  # Runtime
  # ---------------------------------------------------------------------------

  @doc """
  Points the application at this workspace's folder and site.

  Called at boot and after a change. `Blobs.Store` resolves its root when it is
  used, not when it is configured, so setting it here is enough; `HttpSource`
  reads its configuration per request.

  The token is deliberately not part of this — see `apply_credentials/0`.
  """
  @spec apply_runtime_config() :: :ok
  def apply_runtime_config do
    put_log_file()
    Application.put_env(@app, :blob_store, LocalStore)
    Application.put_env(@app, :blob_root, blobs())
    # Archives are built in the workspace too, beside the catalogue they copy:
    # the folder the home screen names is the folder a person looks in.
    Application.put_env(@app, :export_tmp_dir, root())
    put_repo_config()
    put_source_config()
    put_workspace_info()
    forget_env_tokens()
    :ok
  end

  # The tool's log is a file it owns, not the pipe it was started on. The window
  # reads the sidecar's output and stops reading when it closes, and the next
  # write to a pipe nobody reads raises `:badarg` (`:erlang.display_string`,
  # cause `:epipe`) *in whichever process logged* — a sync once died that way, in
  # a page's task, seven frames below anything it had done. The destination is
  # chosen here and not in `config/desktop.exs` because a release bakes its
  # config at build time, and this folder belongs to the person running the
  # tool, not to whoever built it.
  defp put_log_file do
    folder = Path.join(root(), "logs")
    File.mkdir_p(folder)

    with {:ok, handler} <- :logger.get_handler_config(:default) do
      relocate_log(handler, String.to_charlist(Path.join(folder, "desktop.log")))
    end

    :ok
  end

  # `file:` wants a charlist, and the handler will not move house later: its
  # destination is fixed when it is added, so the handler is replaced by one
  # that has everything the build gave it except where it writes.
  defp relocate_log(%{config: %{file: file}}, file), do: :ok

  defp relocate_log(handler, file) do
    :ok = :logger.remove_handler(:default)

    :logger.add_handler(:default, :logger_std_h, %{
      level: handler.level,
      filters: handler.filters,
      filter_default: handler.filter_default,
      formatter: handler.formatter,
      config: %{
        file: file,
        max_no_bytes: 5_000_000,
        max_no_files: 3
      }
    })
  end

  # What only a desktop tool can say about itself, for the MCP configuration tool
  # to include: the folder the catalogue lives in, the address an assistant is
  # pointed at, the site and the account. A function rather than a map because
  # the port is known only once the listener has bound, and a screen that moves
  # the workspace changes the folder while the tool is running. `lib_desktop`
  # hands it over; `lib` never reaches back into this build.
  defp put_workspace_info do
    Application.put_env(@app, :workspace_info, fn ->
      port = Application.get_env(@app, :desktop_port) || port()

      %{
        root: root(),
        site: site(),
        account: email(),
        port: port,
        mcp_url: "http://127.0.0.1:#{port}/api/mcp"
      }
    end)
  end

  @doc """
  Hands the client the workspace's token.

  Apart from `apply_runtime_config/0` because reading the token goes through the
  OS credential store, and that store may put a dialog in front of everything and
  wait for an answer — macOS asks for the login password when an application it
  has not seen before reads the item, and *a copy of the tool is an application it
  has not seen before*, which is how somebody first runs a build they downloaded.
  At boot that dialog is raised before the window exists, and a tool that is
  waiting behind it looks like a tool that never started.

  So the call belongs after the listener has printed its address, with the window
  already on screen to say what is being asked. A token nobody loads is still a
  site that answers 401, which is why it happens at all: `HttpSource` reads its
  configuration per request, so what is set here is in force for every call that
  follows.
  """
  @spec apply_credentials() :: :ok
  def apply_credentials do
    put_credentials()
    put_pace()
    refresh_conflict()
    :ok
  end

  # The limiter is a process, so it is told rather than restarted: a pace changed
  # while a run is going takes effect on the next request, which is the moment it
  # is about.
  defp put_pace do
    {requests_per_second, burst} = pace()

    if Process.whereis(ConfluencePhxMirror.Confluence.RateLimiter),
      do: ConfluencePhxMirror.Confluence.RateLimiter.configure(requests_per_second, burst)
  end

  defp put_credentials do
    case auth_mode() do
      "client_credentials" ->
        # No stored token to hand over: the token is fetched, and the keeper
        # replaces it before it expires.
        put_connection([])
        rotate_token()

      "cookie" ->
        # A session cookie is sent as it was pasted, and expires when the site's
        # session does — which is the connection form's business, not this one's.
        put_connection(cookie: token())

      _token ->
        put_connection(api_token: token())
    end
  end

  # Whether this folder belongs to the site in force is a question about the
  # *applied* connection, so it is asked here and nowhere else: asked at boot
  # before the token and the address were in place, it compared the folder with
  # the site the environment had seeded — a window that said "this folder belongs
  # to localhost, but the tool is set up for dled.atlassian.net" while the line
  # under it read "this workspace mirrors http://localhost:8090".
  #
  # Only while the catalogue is open: the answer lives in it, and a caller that
  # has not started the app is not asking about a folder.
  defp refresh_conflict do
    if Process.whereis(ConfluencePhxMirror.Repo), do: Sites.refresh_conflict()
  end

  # Where the client is told about this workspace, all at once.
  #
  # A connection is an address, an account and a secret, and a call that wrote
  # one of them *while dropping the others* is how a Data Center workspace came
  # to hold a token and no address: the address arrived with the settings, the
  # token a moment later, and the second write took the first one away. What the
  # site then answered was `:host_not_allowed` — a site that could not be
  # reached whatever the token was, reported to the person as a token they had
  # not saved.
  defp put_connection(material) do
    put_http_source([base_url: site(), email: email()] ++ material)
  end

  # ---------------------------------------------------------------------------
  # Application credentials
  # ---------------------------------------------------------------------------

  @doc """
  How fast this workspace may read its site: `requests` in every `per` unit.

  A Data Center install publishes no API limit, so the pace is the operator's
  politeness instead — and it belongs to the connection, beside the site it is
  about. `"2 per second"` is the default: a mirror that reads faster than a
  person can point at it is a mirror that reads a colleague's wiki faster than
  they can answer a question about it.

  The unit is one of `"second"`, `"minute"`, `"hour"`. Anything else — or a count
  that is not a positive whole number — is the default, because a typo must not
  become an unbounded read.
  """
  @spec rate() :: %{requests: pos_integer(), per: String.t()}
  def rate do
    case read()["rate"] do
      %{"requests" => requests, "per" => per}
      when is_integer(requests) and requests > 0 and per in @rate_units ->
        %{requests: requests, per: per}

      _unset_or_typo ->
        @rate_default
    end
  end

  @doc """
  The pace in the units the limiter counts in: requests a second, and a burst.

  The burst is one second's worth, so "2 per second" allows two at once and "60
  per minute" allows one: a pace defined over a minute is a pace to trickle at,
  not a licence to spend sixty in the first breath of it.
  """
  @spec pace() :: {float(), pos_integer()}
  def pace do
    %{requests: requests, per: per} = rate()
    per_second = requests / @rate_seconds[per]
    {per_second, max(round(per_second), 1)}
  end

  @doc """
  How this workspace signs in: `"token"` (a personal or API token, the tool's
  own reader) or `"client_credentials"` (an application in the provider's
  directory, exchanging its id and secret for a token).

  A recorded settings file from before this existed has no `auth` and is a
  token: that is what the tool was.
  """
  @spec auth_mode() :: String.t()
  def auth_mode do
    case read()["auth"] do
      %{"mode" => "client_credentials"} -> "client_credentials"
      %{"mode" => "cookie"} -> "cookie"
      _token -> "token"
    end
  end

  @doc "Whether this workspace signs in as an application."
  @spec client_credentials?() :: boolean()
  def client_credentials?, do: auth_mode() == "client_credentials"

  @doc "What the token endpoint is told, as `Auth.ClientCredentials` wants it."
  @spec client_settings(map() | nil) :: map()
  def client_settings(named \\ nil) do
    # The settings file and the form spell the provider's fields the same way,
    # so a connection that is not saved yet answers the same question from what
    # is in the form (`probe/1`) and one that is answers it from the file.
    auth = named || read()["auth"] || %{}

    %{
      issuer: blank(auth["issuer"]),
      token_url: blank(auth["token_url"]),
      client_id: blank(auth["client_id"]),
      scope: blank(auth["scope"]),
      # The transport, when the deployment names one: a test hands in its own so
      # the exchange is exercised without a network, and a tool started from the
      # window has none.
      req_options: Application.get_env(:confluence_phx_mirror, :auth_req_options, [])
    }
  end

  @doc """
  Fetches a token with the application's credentials and hands it to the client
  this workspace reads through.

  Answers the lifetime the provider gave, in seconds, so the caller knows when to
  ask again. A failure leaves the previous token in place: a provider that is
  briefly unreachable must not stop a mirror whose token is still good.
  """
  @spec rotate_token() :: {:ok, pos_integer()} | {:error, term()}
  def rotate_token do
    with true <- client_credentials?(),
         {:ok, secret} <- oauth_secret(),
         {:ok, %{token: token, expires_in: seconds}} <-
           ConfluencePhxMirror.Auth.ClientCredentials.fetch(client_settings(), secret) do
      put_connection(api_token: token)
      {:ok, seconds}
    else
      false -> {:error, :not_configured}
      {:error, reason} -> {:error, reason}
    end
  end

  # The application's secret is filed apart from a personal token for the same
  # site: one site may be reached both ways, and one must never be read as the
  # other.
  @doc "The client secret, from the credential store."
  @spec oauth_secret() :: {:ok, String.t()} | {:error, :not_found}
  def oauth_secret do
    case oauth_account(site()) do
      nil -> {:error, :not_found}
      id -> Credentials.fetch(id)
    end
  end

  @doc "The credential-store account a client secret for `site` belongs to."
  @spec oauth_account(String.t() | nil) :: String.t() | nil
  def oauth_account(site) do
    case account(site) do
      nil -> nil
      id -> id <> ":oauth"
    end
  end

  # The repo reads `:database` when it starts, so the path is written here first.
  # The pool is the fallback for a build config that set none: readers read beside
  # the ingest under WAL, so one connection is a queue nobody needs.
  defp put_repo_config do
    current = Application.get_env(@app, ConfluencePhxMirror.Repo, [])

    Application.put_env(
      @app,
      ConfluencePhxMirror.Repo,
      current
      |> Keyword.put(:database, database())
      |> Keyword.put_new(:journal_mode, :wal)
      |> Keyword.put_new(:pool_size, 4)
    )
  end

  # ---------------------------------------------------------------------------
  # The file
  # ---------------------------------------------------------------------------

  defp read do
    with {:ok, contents} <- File.read(file()),
         {:ok, settings} when is_map(settings) <- JSON.decode(contents) do
      settings
    else
      {:error, :enoent} ->
        %{}

      other ->
        # Unreadable settings are not a reason to stop: every field has a
        # default. They are a reason to say so, once.
        Logger.warning("ignoring unreadable settings at #{file()}: #{inspect(other)}")
        %{}
    end
  end

  defp update(fun) do
    settings = fun.(read())
    write(settings)
    settings
  end

  defp write(settings) do
    File.mkdir_p!(Path.dirname(file()))
    File.write!(file(), JSON.encode_to_iodata!(settings))
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp token do
    case secret() do
      {:ok, token} -> token
      {:error, _none} -> nil
    end
  end

  # A deployment that named no source falls back to the demo snapshot, which is
  # the right answer for a mirror nobody has set up. A workspace that knows its
  # site is not that: reading the demo after a person typed their site would
  # ignore the only thing they told us. An operator who named a source out loud
  # keeps it.
  #
  # `present?/1` and not `blank/1`: this is a question, and `blank/1` answers with
  # the *value* — so `cond do blank(site()) -> :ok` was true for every site ever
  # configured, and the tool stayed on the demo snapshot. It only ever reached a
  # real site because `config/runtime.exs` picks `HttpSource` when
  # `CM_CONFLUENCE_SITE`, `CM_ATL_EMAIL` and `CM_ATL_TOKEN` are all exported —
  # which a window started by double-clicking has not got, and the app then
  # refused to start on a folder that belonged to its own site.
  defp put_source_config do
    cond do
      not present?(site()) -> :ok
      present?(System.get_env("CM_SOURCE")) -> :ok
      true -> Application.put_env(@app, :source, source_module())
    end
  end

  # Only keys with a value: the client reads what is there and falls back to its
  # own defaults, and a nil in this list would be a value. They are written to the
  # client this workspace reads through, so a Data Center workspace's address lands
  # where its client looks for it — and never with an `:email`, which no Data Center
  # personal access token has.
  #
  # The three connection keys are *replaced*, not merged. Merging kept the previous
  # site's account when the field was cleared, and the client's other settings
  # (`page_size`, `retries`, `spaces`) are not this function's to touch.
  @connection_keys [:base_url, :email, :api_token, :cookie, :username, :password]

  defp put_http_source(pairs) do
    module = source_module()
    pairs = if module == DcHttpSource, do: Keyword.drop(pairs, [:email]), else: pairs

    kept = Keyword.drop(Application.get_env(@app, module, []), @connection_keys)
    written = Enum.reject(pairs, fn {_key, value} -> blank(value) == nil end)

    Application.put_env(@app, module, Keyword.merge(kept, written))

    # The edition this workspace does not use keeps no connection at all. It
    # used to keep whatever the process environment had seeded — and the shared
    # parser read *that* module's base URL, so a Data Center mirror of
    # `localhost:8090` stored `https://dled.atlassian.net/wiki/spaces/…` for every
    # page: `HttpSource`'s address, left over from the operator's shell. The
    # parser takes its site from the client that fetched the record now
    # (`Confluence.WebAddress`); this is the other half, so no code can read a
    # site this workspace is not.
    Application.put_env(
      @app,
      other_edition(module),
      Keyword.drop(Application.get_env(@app, other_edition(module), []), @connection_keys)
    )
  end

  defp other_edition(DcHttpSource), do: HttpSource
  defp other_edition(_cloud), do: DcHttpSource

  @doc """
  Forgets any token `config/runtime.exs` seeded from the environment.

  A server reads its token from `CM_DC_TOKEN` or `CM_ATL_TOKEN` at boot. The tool
  keeps one token per site in the machine's credential store and writes it with
  `apply_credentials/0` once the window is up — so what the environment left
  behind must not stand in for a token this workspace does not have. Least of all
  a Cloud token, seeded into *both* clients, arriving at a Data Center address.
  """
  @spec forget_env_tokens() :: :ok
  def forget_env_tokens do
    for module <- [HttpSource, DcHttpSource] do
      config = Application.get_env(@app, module, [])
      Application.put_env(@app, module, Keyword.delete(config, :api_token))
    end

    :ok
  end

  # A secret is required, not defaulted: an empty one would be stored and then
  # fail as an authentication error from Confluence, which says the wrong thing
  # about what went wrong.
  # The submitted token, or the one this site already has. A blank field is
  # "keep what is stored *for this address*": changing the site therefore needs
  # a token of its own, instead of silently carrying the previous site's over.
  defp secret(attrs, account) do
    case blank(attrs[:secret] || attrs["secret"]) do
      nil ->
        # A blank field is "keep what is stored for this site and this way of
        # signing in". An application's secret is never the personal token beside
        # it, which is why the account is asked for rather than a token. A
        # missing one is named by kind: "a token is needed" is not what a form
        # says to somebody who has just switched to a browser session.
        case account && Credentials.fetch(account) do
          {:ok, secret} -> {:ok, secret}
          _none -> {:error, {:secret_required, secret_kind(attrs)}}
        end

      secret ->
        {:ok, secret}
    end
  end

  # The kind of secret a submission is about, from the way of signing in it
  # chose. Public because the screen that describes the field asks the same
  # question.
  @spec secret_kind(map()) :: :client_secret | :session_cookie | :token
  def secret_kind(attrs) do
    case blank(attrs[:auth_mode] || attrs["auth_mode"]) do
      "client_credentials" -> :client_secret
      "cookie" -> :session_cookie
      _token -> :token
    end
  end

  @doc "What a kind of secret is called on the screens."
  @spec secret_noun(:client_secret | :session_cookie | :token) :: String.t()
  def secret_noun(:client_secret), do: "client secret"
  def secret_noun(:session_cookie), do: "session cookie (JSESSIONID)"
  def secret_noun(:token), do: "token"

  # One rule, in `SiteUrl`: a bare `acme.atlassian.net` is the same site as
  # `https://acme.atlassian.net`, and what gets *stored* is the canonical
  # spelling — the HTTP client is handed this string as its base URL, and a
  # schemeless one is not a URL it can call.
  defp validate_site(attrs) do
    case blank(attrs[:site] || attrs["site"]) do
      nil ->
        {:error, :site_required}

      site ->
        case ConfluencePhxMirror.SiteUrl.normalize(site) do
          nil -> {:error, {:invalid_site, site}}
          url -> {:ok, url}
        end
    end
  end

  defp blank(nil), do: nil
  defp blank(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)

  # A question about a value, where `blank/1` is the value itself. Two different
  # jobs: `blank(attrs[:root])` wants nil-or-the-path, `present?(site())` wants a
  # yes or a no. Using `blank/1` as a condition reads as one and behaves as the
  # other, which is a bug that hides until the environment stops covering it.
  defp present?(value), do: blank(value) != nil

  defp create(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cannot_create, path, reason}}
    end
  end
end
