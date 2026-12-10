defmodule ConfluencePhxMirror.Settings do
  @moduledoc """
  The configuration an administrator can change while the mirror runs.

  Everything here has a **default taken from the deployment's own
  configuration** (`config/*.exs` and the `CM_*` variables that feed it), so a
  mirror nobody has touched in the browser behaves exactly as its config says. A
  stored value is an override of that default; clearing it hands the decision
  back. This is the difference between "a second default in a different place"
  and a real setting.

  The keys, their types and where each default comes from are declared once in
  `ConfluencePhxMirror.Settings.Catalogue`; this module is what reads and writes
  them. A setting only lives there when the code that cares about it reads it
  while serving a request or running a job. Anything read once at boot — the
  source, the credentials, the database, the proxy's identity headers — stays
  environment-only, and `/admin/settings` says so rather than pretending
  otherwise.

  Adding a setting needs no migration: `settings` is a key/value table, so a
  key it has never seen is simply absent, and a key this code no longer knows is
  ignored when the table is loaded.

  ## Reads and writes

  Reads never touch the database: `load/0` fills `:persistent_term` at boot and
  every write refreshes it.

  A write is **one transaction**: the rows and the audit entry commit together
  or not at all, and the cache is updated only after the commit returns. A
  change that cannot be audited therefore does not happen, and a failed save
  leaves both the table and the running site exactly as they were.
  """

  require Logger

  # `from/2` only: importing the whole of Ecto.Query would shadow this module's
  # own `update/2`.
  import Ecto.Query, only: [from: 2]

  alias ConfluencePhxMirror.{Audit, Repo}
  alias ConfluencePhxMirror.Audit.Entry
  alias ConfluencePhxMirror.Settings.Catalogue
  alias ConfluencePhxMirror.Settings.Setting

  # A list is a stored value too: a csv setting (`sync.spaces`) is a list of keys.
  @type value :: String.t() | boolean() | integer() | [String.t()] | nil
  @type changes :: %{optional(String.t()) => value()}

  # What a deployment that never mentions a sender mails as — the same pair the
  # message builders fall back to, so nothing changes until somebody decides.
  @default_sender {"Confluence Mirror", "mirror@localhost"}

  @doc "Every key an administrator can own, in a stable order."
  @spec keys() :: [String.t()]
  def keys, do: Catalogue.keys()

  @doc "Whether `key` is a setting this mirror knows."
  @spec known?(String.t()) :: boolean()
  def known?(key), do: Catalogue.known?(key)

  @doc """
  What applies when nothing is stored: the deployment's own configuration.

  `nil` means the deployment says nothing either — the caller decides what to do
  with that (a reader limit falls back to the built-in floor, an empty theme to
  the compiled-in default).
  """
  @spec default(String.t()) :: value()
  def default(key), do: resolve(fetch!(key).default)

  @doc "The value an administrator stored, or `nil` when they never decided."
  @spec stored(String.t()) :: value()
  def stored(key), do: :persistent_term.get(term(key), nil)

  @doc "The value in force: the stored one, else the deployment's default."
  @spec effective(String.t()) :: value()
  def effective(key) do
    case stored(key) do
      nil -> default(key)
      value -> value
    end
  end

  @doc """
  The hosts a widget connector may embed, normalised by `Sync.Embeds`.

  Empty means nothing is embedded anywhere, which is the safe default: a mirror
  that must load a third party to draw a page is a mirror that talks to whoever
  a page's author typed in.
  """
  @spec embed_hosts() :: [String.t()]
  def embed_hosts, do: effective("embeds.hosts") || []

  @doc "The theme every reader wears."
  @spec theme() :: String.t() | nil
  def theme, do: effective("theme")

  @doc """
  The mail adapter's configuration, from the settings in force.

  What the deployment configured is the baseline — `config/runtime.exs` puts
  the `SMTP_*` values there — and a stored value replaces its part of it. The
  password never is one of them: it is read from the deployment alone, so a
  secret cannot end up in this database and in every backup of it.

  With no relay anywhere, the result has no `:relay` key and Swoosh keeps
  whatever adapter the deployment chose, which is Local's "write it to a file".

  Whichever relay answers, the connection verifies it: the certificate must
  chain to the system's roots and name the relay. OTP would otherwise refuse a
  relay behind a cross-signed chain — Brevo's, for instance — so `tls_options`
  are built here rather than left to `gen_smtp`'s defaults, which are neither
  the relay's name nor a chained root.
  """
  @spec mail_configuration() :: keyword()
  def mail_configuration do
    base = Application.get_env(:confluence_phx_mirror, ConfluencePhxMirror.Mailer, [])
    relay = blank(stored_value("mail.relay"))

    if relay do
      base
      |> Keyword.put(:adapter, Swoosh.Adapters.SMTP)
      |> Keyword.put(:relay, relay)
      |> Keyword.put(:port, effective("mail.port") || 587)
      |> Keyword.put(:username, blank(stored_value("mail.username")))
      |> Keyword.put(:tls, word(effective("mail.tls"), :always))
      |> Keyword.put(:auth, word(effective("mail.auth"), :always))
      |> Keyword.put(:tls_options, tls_options(relay))
    else
      base
    end
  end

  # What a TLS connection to `relay` has to prove. `depth: 99` is not slack: a
  # relay whose chain carries a cross-signed root does not fit OTP's default
  # depth, and the handshake fails as if the certificate were wrong.
  defp tls_options(relay) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 99,
      server_name_indication: String.to_charlist(relay),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  # A blank field means "no decision": the deployment's value is what is in
  # force, which is also what a stored row of an older version cannot override
  # any more (the password is read from nowhere but the deployment).
  defp stored_value(key) do
    case stored(key) do
      nil -> default(key)
      value -> value
    end
  end

  @doc """
  Who the mirror's mail is from, as `{name, address}`.

  A relay accepts only a sender it hosts or has verified — Brevo answers
  anything else with a 550 — and that address is rarely the account that
  authenticates, which is why it is a decision of its own rather than the
  `mail.username`. `ConfluencePhxMirror.Mailer` hands this to every message
  builder, so a stored sender is what a reader actually receives.
  """
  @spec mail_sender() :: {String.t(), String.t()}
  def mail_sender, do: {effective("mail.from_name"), effective("mail.from")}

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp word("never", _fallback), do: :never
  defp word("always", _fallback), do: :always
  defp word(nil, fallback), do: fallback

  @doc """
  Where a reader lands: the mirror's home screen, or the space directory.

  Confluence's own *site home page* is not readable over REST, so this one is
  the mirror's decision rather than a copy of the site's.
  """
  @spec landing_page() :: String.t()
  def landing_page, do: effective("site.landing_page")

  @doc "Requests a reader may make per minute in `scope` (`:html`, `:api`, `:attachments`)."
  @spec reader_limit(atom() | String.t()) :: pos_integer()
  def reader_limit(scope), do: effective("reader.#{scope}_limit")

  @doc "Whether the mirror sends notification mail at all."
  @spec notifications_enabled?() :: boolean()
  def notifications_enabled?, do: effective("notifications.enabled")

  @doc "The UTC hour the daily digest goes out."
  @spec digest_hour_utc() :: 0..23
  def digest_hour_utc, do: effective("notifications.digest_hour_utc")

  @doc "Whether the webhook intake accepts deliveries at all."
  @spec webhook_enabled?() :: boolean()
  def webhook_enabled?, do: effective("webhook.enabled")

  @doc "Whether webhook deliveries must be signed."
  @spec webhook_require_signature() :: boolean() | nil
  def webhook_require_signature, do: effective("webhook.require_signature")

  @doc "Deliveries accepted per address per minute."
  @spec webhook_rate_limit() :: pos_integer() | nil
  def webhook_rate_limit, do: effective("webhook.rate_limit")

  @doc "How many search hits one reader page shows."
  @spec search_page_size() :: pos_integer()
  def search_page_size, do: effective("search.page_size")
  @doc "How many results a caller gets when it names no limit."
  @spec search_default_limit() :: pos_integer()
  def search_default_limit, do: effective("search.default_limit")

  @doc "The most results one search may return, whatever a caller asks for."
  @spec search_max_results() :: pos_integer()
  def search_max_results, do: effective("search.max_results")

  @doc "How long a magic sign-in link stays usable."
  @spec login_token_minutes() :: pos_integer()
  def login_token_minutes, do: effective("accounts.login_token_minutes")

  @doc "Pages a sync run writes at once."
  @spec sync_concurrency() :: pos_integer()
  def sync_concurrency, do: effective("sync.concurrency")

  @doc """
  How long a deleted space or page waits in the trash before its rows and its
  attachment files are purged, in days. `0` keeps the trash until somebody
  empties it by hand.
  """
  @spec trash_retention_days() :: non_neg_integer()
  def trash_retention_days, do: effective("trash.retention_days")

  @doc "Changed pages one run fetches details for."
  @spec sync_detail_backlog() :: pos_integer()
  def sync_detail_backlog, do: effective("sync.detail_backlog")

  @doc "How far back a run asks Confluence for changes, in seconds."
  @spec sync_lookback_seconds() :: pos_integer()
  def sync_lookback_seconds, do: effective("sync.lookback_seconds")

  @doc "The gap between scheduled runs, in seconds."
  @spec sync_interval_seconds() :: pos_integer()
  def sync_interval_seconds, do: effective("sync.interval_seconds")

  @doc "The gap between missing-pages passes, in seconds; 0 means the button only."
  @spec reconcile_interval_seconds() :: non_neg_integer()
  def reconcile_interval_seconds, do: effective("sync.reconcile_interval_seconds")

  @doc """
  How often a live doc is read again, in seconds.

  A live doc is a page several people edit at once, so its version moves
  continuously and every move would be a full read, render and detail pass for
  a body that differs only in the typing. The mirror reads one at most this
  often and says how old its copy is; an administrator's resync ignores it.
  """
  @spec live_doc_refresh_seconds() :: pos_integer()
  def live_doc_refresh_seconds, do: effective("sync.live_doc_refresh_seconds")

  @doc "Pages one Confluence listing call asks for."
  @spec confluence_page_size() :: pos_integer()
  def confluence_page_size, do: effective("confluence.page_size")

  @doc """
  Whether Confluence calls are paused.

  A paused mirror reads nothing from the site: runs are refused before they
  start, queued jobs wait for the resume, and the screens that would otherwise
  say "sync now" say why they cannot. Reader pages keep serving what is already
  mirrored, and say that it is what was there when the pause began.
  """
  @spec sync_paused?() :: boolean()
  def sync_paused?, do: effective("sync.paused") == true

  @doc """
  What a run says when it stopped because of the switch above.

  One spelling: the sync's own check and both HTTP clients quote it, so a run
  that stopped from inside a retry and one stopped between two pages read the
  same on the row.
  """
  @spec paused_sentence() :: String.t()
  def paused_sentence, do: "the mirror was set to stop reading"

  @doc """
  Whether the mail queue is paused.

  A paused queue keeps filling and nothing leaves the mirror: instant
  notifications and the digest wait where they are and go out after the resume,
  and a reader's test message is refused. Sign-in links are not queued and are
  not affected — a pause that locked readers out would be a foot-gun, not a
  switch.
  """
  @spec mail_paused?() :: boolean()
  def mail_paused?, do: effective("mail.paused") == true

  @doc """
  How long a burst of changes is collected before one message goes out.

  `Notifications.EmailWorker` schedules a reader's send a window ahead and lets
  every change in between join it, so a sync of a hundred pages is one message
  per reader rather than a hundred.
  """
  @spec notification_window_seconds() :: pos_integer()
  def notification_window_seconds, do: effective("notifications.window_seconds")

  @doc """
  How many messages the provider allows the mirror in one day.

  `Mail.Budget` counts against this before handing a message over, because a
  relay that refuses one has already cost the reader it was for.
  """
  @spec mail_per_day() :: pos_integer()
  def mail_per_day, do: effective("mail.per_day")

  @doc """
  Space keys an administrator added on top of the deployment's own list.

  Empty means "none added", never "no spaces": the deployment's `CM_SPACES` is
  the floor and `ConfluencePhxMirror.Sync.SpaceScope` merges the two.
  """
  @spec wanted_spaces() :: [String.t()]
  def wanted_spaces do
    case effective("sync.spaces") do
      nil -> []
      keys -> keys
    end
  end

  @doc "Whether a whole-site export includes personal spaces."
  @spec export_personal_spaces?() :: boolean()
  def export_personal_spaces?, do: effective("export.personal_spaces") == true

  @doc """
  Whether a whole-site export is prepared on disk before it is downloaded.

  On, the archive is written to the deployment's export folder —
  `ConfluencePhxMirror.Export.Folder`, `CM_EXPORT_TMP_DIR` — and served as a
  file: with a length, resumable, and one build at a time. Off, it is generated
  while it is sent, which is the cheapest thing a small mirror can do and cannot
  be resumed.
  """
  @spec export_prepared?() :: boolean()
  def export_prepared?, do: effective("export.prepared") == true

  @doc "How often the admin overview re-reads its numbers, in seconds."
  @spec dashboard_refresh_seconds() :: pos_integer()
  def dashboard_refresh_seconds, do: effective("dashboard.refresh_seconds")

  @doc """
  Loads every stored setting into memory. Called once, after the repository is
  up, so the request path never reads the table.
  """
  @spec load() :: :ok
  def load do
    stored =
      from(s in Setting, where: s.key in ^keys(), select: {s.key, s.value})
      |> Repo.all()
      |> Map.new()

    Enum.each(Catalogue.all(), fn {key, _spec} ->
      :persistent_term.put(term(key), decode(key, Map.get(stored, key)))
    end)
  end

  @doc "Re-reads the table, e.g. after a manual `UPDATE` in psql."
  @spec reload() :: :ok
  def reload, do: load()

  @doc """
  Drops the cached values without reading the table.

  The cache is `:persistent_term`, which a rolled-back test transaction does not
  roll back: a test that stored a setting would leave the next one rendering a
  value nobody chose. `reload/0` cannot put the cache back in that case, because
  the uncommitted row is still visible while the test cleans up — so the suite
  forgets between tests instead.
  """
  @spec forget() :: :ok
  def forget do
    Enum.each(Catalogue.all(), fn {key, _spec} -> :persistent_term.erase(term(key)) end)
    :ok
  end

  @doc """
  Applies several settings as one change.

  Every value is validated first; then the rows and a single audit entry are
  written in one transaction; then the cache is updated. `nil` or a blank string
  clears a key, so the deployment's default applies again.

      {:ok, %{"reader.html_limit" => 240}}      = Settings.update(%{"reader.html_limit" => "240"}, actor)
      {:error, {:invalid_value, "reader.api_limit", "lots"}} = ...
  """
  @spec update(changes(), Audit.actor()) :: {:ok, changes()} | {:error, term()}
  def update(changes, actor) when is_map(changes) do
    with {:ok, cast} <- cast_all(changes) do
      commit(cast, actor)
    end
  end

  @doc "Hands `keys` back to the deployment's configuration."
  @spec clear([String.t()], Audit.actor()) :: {:ok, changes()} | {:error, term()}
  def clear(keys, actor) when is_list(keys) do
    update(Map.new(keys, &{&1, nil}), actor)
  end

  @doc "Sets the theme, or clears it with `nil`/`\"\"`."
  @spec put_theme(String.t() | nil, Audit.actor()) :: {:ok, changes()} | {:error, term()}
  def put_theme(name, actor), do: update(%{"theme" => name}, actor)

  @doc "Requires webhook signatures, accepts unsigned deliveries, or drops the decision."
  @spec put_webhook_require_signature(boolean() | nil, Audit.actor()) ::
          {:ok, changes()} | {:error, term()}
  def put_webhook_require_signature(required?, actor) do
    update(%{"webhook.require_signature" => required?}, actor)
  end

  @doc "Accepts webhook deliveries, refuses them, or drops the decision."
  @spec put_webhook_enabled(boolean() | nil, Audit.actor()) ::
          {:ok, changes()} | {:error, term()}
  def put_webhook_enabled(enabled?, actor) do
    update(%{"webhook.enabled" => enabled?}, actor)
  end

  @doc "Caps the webhook intake at `per_minute`, or drops the decision with `nil`."
  @spec put_webhook_rate_limit(pos_integer() | nil, Audit.actor()) ::
          {:ok, changes()} | {:error, term()}
  def put_webhook_rate_limit(per_minute, actor) do
    update(%{"webhook.rate_limit" => per_minute}, actor)
  end

  defp commit(changes, actor) do
    result =
      Repo.transaction(fn ->
        Enum.each(changes, fn {key, value} -> write_row(key, value) end)
        audit(actor, changes)
      end)

    case result do
      {:ok, _} ->
        put_cache(changes)
        ConfluencePhxMirror.Mailer.configure()
        {:ok, changes}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_row(key, nil) do
    Repo.delete_all(from s in Setting, where: s.key == ^key)
    :ok
  end

  defp write_row(key, value) do
    %Setting{}
    |> Setting.changeset(%{key: key, value: encode(value)})
    |> Repo.insert(on_conflict: {:replace, [:value]}, conflict_target: :key)
    |> case do
      {:ok, _row} -> :ok
      {:error, changeset} -> Repo.rollback({:not_stored, key, changeset})
    end
  end

  # `Audit.log/2` raises when it cannot write: inside this transaction that
  # rolls the rows back with it, which is the whole point — an unauditable
  # change does not happen.
  defp audit(actor, changes) do
    Audit.log(actor, entry(changes))
  rescue
    error -> Repo.rollback({:not_audited, error})
  end

  defp entry(changes) do
    Entry.new(
      "settings.updated",
      "settings",
      changes |> Map.keys() |> Enum.sort() |> Enum.join(","),
      %{"changes" => Map.new(changes, fn {key, value} -> {key, spoken(value)} end)}
    )
  end

  defp spoken(nil), do: "deployment default"
  defp spoken(value) when is_boolean(value), do: value
  defp spoken(value), do: to_string(value)

  defp put_cache(changes) do
    Enum.each(changes, fn {key, value} -> :persistent_term.put(term(key), value) end)
  end

  defp cast_all(changes) do
    Enum.reduce_while(changes, {:ok, %{}}, fn {key, value}, {:ok, cast} ->
      case cast_one(to_string(key), value) do
        {:ok, value} -> {:cont, {:ok, Map.put(cast, to_string(key), value)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp cast_one(key, value) do
    if known?(key) do
      case coerce(fetch!(key).type, blank_to_nil(value)) do
        {:ok, cast} -> {:ok, cast}
        :error -> {:error, {:invalid_value, key, value}}
      end
    else
      {:error, {:unknown_key, key}}
    end
  end

  # A blank field in a form means "no decision" whatever the type, which is how
  # the deployment's default comes back without a second kind of button.
  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(value), do: value

  # One clause per type over one function per type: the dispatch reads as a
  # table, and the score is taken of small pieces instead of their union. Every
  # type the catalogue declares is here, so there is no catch-all to hide a
  # sixth one: a setting whose type nobody implemented raises on its first
  # write instead of being stored as something it is not.
  defp coerce(:string, value), do: as_string(value)
  defp coerce(:boolean, value), do: as_boolean(value)
  defp coerce(:pos_integer, value), do: as_positive(value)
  defp coerce(:non_negative, value), do: as_non_negative(value)
  defp coerce(:hour, value), do: as_hour(value)
  defp coerce(:csv, value), do: as_keys(value)
  defp coerce({:choice, choices}, value), do: as_choice(value, choices)

  defp as_string(nil), do: {:ok, nil}

  defp as_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp as_string(_value), do: :error

  # One of the values the catalogue lists, and nothing else: a stored landing
  # page the router does not know would be a broken home page, not a typo.
  defp as_choice(nil, _choices), do: {:ok, nil}

  defp as_choice(value, choices) when is_binary(value) do
    trimmed = String.trim(value)

    if List.keymember?(choices, trimmed, 0), do: {:ok, trimmed}, else: :error
  end

  defp as_choice(_value, _choices), do: :error

  defp as_boolean(value) when is_boolean(value), do: {:ok, value}
  defp as_boolean(nil), do: {:ok, nil}

  defp as_boolean(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      truthy when truthy in ~w(true 1 yes on) -> {:ok, true}
      falsy when falsy in ~w(false 0 no off) -> {:ok, false}
      _other -> :error
    end
  end

  defp as_boolean(_value), do: :error

  defp as_positive(nil), do: {:ok, nil}

  defp as_positive(value) do
    case to_integer(value) do
      number when is_integer(number) and number > 0 -> {:ok, number}
      _other -> :error
    end
  end

  # A count where zero is a decision of its own, not a missing value: an interval
  # of 0 is how an administrator turns a schedule off.
  defp as_non_negative(nil), do: {:ok, nil}

  defp as_non_negative(value) do
    case to_integer(value) do
      number when is_integer(number) and number >= 0 -> {:ok, number}
      _other -> :error
    end
  end

  defp as_hour(nil), do: {:ok, nil}

  defp as_hour(value) do
    case to_integer(value) do
      hour when is_integer(hour) and hour in 0..23 -> {:ok, hour}
      _other -> :error
    end
  end

  # A comma-separated list of space keys. Empty means no additions at all, so a
  # cleared field is a delete and the deployment's list applies alone.
  defp as_keys(nil), do: {:ok, nil}

  defp as_keys(value) when is_binary(value) do
    case split_keys(value) do
      [] -> {:ok, nil}
      keys -> {:ok, keys}
    end
  end

  defp as_keys(value) when is_list(value) do
    value |> Enum.map_join(",", &to_string/1) |> as_keys()
  end

  defp as_keys(_value), do: :error

  defp split_keys(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp to_integer(value) when is_integer(value), do: value

  defp to_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _other -> :error
    end
  end

  defp to_integer(_value), do: :error

  # A hand-edited row that no longer parses is worth a warning, not a crash: the
  # site keeps serving the deployment's default.
  defp decode(_key, nil), do: nil

  defp decode(key, value) do
    case coerce(fetch!(key).type, value) do
      {:ok, cast} ->
        cast

      :error ->
        Logger.warning(
          "ignoring unreadable setting #{key} (stored as #{inspect(value)}); " <>
            "the deployment's own value applies"
        )

        nil
    end
  end

  # `nil` never reaches here: `write_row/2` turns "no decision" into a delete.
  defp encode(value) when is_binary(value), do: value
  defp encode(value) when is_integer(value), do: Integer.to_string(value)
  defp encode(value) when is_boolean(value), do: to_string(value)
  defp encode(keys) when is_list(keys), do: Enum.join(keys, ",")

  defp fetch!(key), do: Catalogue.fetch!(key)

  defp term(key), do: {__MODULE__, key}

  defp configured(key), do: Application.get_env(:confluence_phx_mirror, key)

  # Where each default comes from: the same keys the environment sets, so a
  # setting and its variable can never drift apart.
  defp resolve(:theme), do: configured(:theme)

  # `CM_EMBED_HOSTS` is the deployment's answer; a stored list replaces it.
  defp resolve(:embed_hosts), do: configured(:embed_hosts) || []

  # What a deployment says about the mail queue: `MIRROR_MAIL_PAUSED`.
  defp resolve(:mail_paused), do: Application.get_env(:confluence_phx_mirror, :mail_paused, false)

  # What the mirror does when an administrator has not chosen: its own home
  # screen, which is what every mirror did before this setting existed.
  defp resolve(:landing_page) do
    Application.get_env(:confluence_phx_mirror, :landing_page, "home")
  end

  defp resolve({:reader_limit, scope, floor}), do: reader_default(scope, floor)
  defp resolve({:notification, key, floor}), do: notification_default(key, floor)

  # The mail server is the one setting whose default *is* the adapter config, so
  # it is read from where `config/runtime.exs` put it.
  defp resolve({:mail, key, floor}) do
    :confluence_phx_mirror
    |> Application.get_env(ConfluencePhxMirror.Mailer, [])
    |> Keyword.get(key, floor)
    |> mail_value(key)
  end

  # The sender is one deployment value with two halves, and it belongs to no
  # adapter: `:mail_from` is where `config/runtime.exs` puts `MIRROR_MAIL_FROM`
  # and `MIRROR_MAIL_FROM_NAME`.
  defp resolve({:mail_from, part}) do
    {name, address} =
      Application.get_env(:confluence_phx_mirror, :mail_from, @default_sender)

    case part do
      :name -> name
      :address -> address
    end
  end

  defp resolve({:webhook, :enabled, default}), do: env(:webhooks, :enabled, default)

  defp resolve({:webhook, :require_signature}) do
    env(:webhooks, :require_signature, false)
  end

  defp resolve({:webhook, :limit}), do: env(:webhook_rate_limit, :limit, 60)

  defp resolve({:search, key, floor}), do: env(:search, key, floor)

  defp resolve({:mail_daily, key, floor}), do: env(:mail_daily, key, floor)

  defp resolve({:sync, key, floor}), do: env(:sync, key, floor)

  # The source's own options, the way `Sync` reads them: a demo snapshot keeps
  # its own values even when the HTTP source is configured for a live site.
  defp resolve({:source, key, floor}) do
    env(ConfluencePhxMirror.Confluence.Source.source(), key, floor)
  end

  defp resolve({:accounts, key, floor}), do: env(:accounts, key, floor)

  defp resolve({:trash, key, floor}), do: env(:trash, key, floor)

  defp resolve({:admin_stats_refresh_seconds, floor}) do
    Application.get_env(:confluence_phx_mirror, :admin_stats_refresh_seconds, floor)
  end

  # The runtime list adds to the deployment's, so its own default is "nothing
  # added" — `Sync.SpaceScope` is what merges the two.
  defp resolve(:no_additions), do: []

  defp resolve(:export_personal_spaces) do
    Application.get_env(:confluence_phx_mirror, :export_personal_spaces, false)
  end

  defp resolve(:export_prepared) do
    Application.get_env(:confluence_phx_mirror, :export_prepared, false)
  end

  defp reader_default(scope, floor) do
    :confluence_phx_mirror
    |> Application.get_env(:reader_rate_limit, [])
    |> Keyword.get(scope, [])
    |> Keyword.get(:limit, floor)
  end

  # One group of the deployment's own configuration, read the way every key in
  # it is written: a keyword list under this application, with the catalogue's
  # floor as the answer when the deployment said nothing.
  defp env(group, key, floor) do
    :confluence_phx_mirror |> Application.get_env(group, []) |> Keyword.get(key, floor)
  end

  defp notification_default(key, floor) do
    :confluence_phx_mirror
    |> Application.get_env(:notifications, [])
    |> Keyword.get(key, floor)
  end

  # `tls`/`auth` are atoms in Swoosh's config and words on the screen.
  defp mail_value(value, key) when key in [:tls, :auth] and is_atom(value),
    do: to_string(value)

  defp mail_value(value, _key), do: value
end
