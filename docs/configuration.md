# Configuration

Everything the mirror reads from the environment, plus the one compile-free
customisation point (themes). The app is configured only through the environment
(12-factor).

This file is the exhaustive list, so keep it honest: if a variable is read in
`config/` or `lib/`, it belongs here.

## Two kinds of setting

| Kind | Where you change it | Applies |
| --- | --- | --- |
| **Live** — read per request or per job | `/admin/settings`, or the variable | at once |
| **Boot** — everything else | the variable, then restart | on the next boot |

Booleans accept `1`, `true` or `yes`. A running development server does **not**
reload `config/*.exs` changes.

Sections: [live settings](#live-settings) ·
[platform](#platform) ·
[source and sync](#source-and-sync) ·
[accounts and sign-in](#accounts-and-sign-in) ·
[webhooks](#webhooks) · [search](#search) ·
[API description](#api-description) · [exports](#exports) ·
[mail](#mail-and-notifications) · [storage](#storage) ·
[reader rate limits](#reader-rate-limits) · [themes](#themes) ·
[development defaults](#development-defaults)

## Live settings

These are read *while* the mirror serves a request or runs a job. An
administrator changes them on `/admin/settings` and the change takes effect at
once. The variable seeds the value a mirror nobody has touched uses, and *use
the deployment's values* hands a group back to it.

The declared list is `ConfluencePhxMirror.Settings.Catalogue`; a save writes the
`settings` table, audited as `settings.updated`. Adding a setting needs **no
migration** — `settings` is a key/value table, so a key it has never seen is
simply absent, and one the code no longer knows is ignored on load. Upgrading
and rolling back never touch stored decisions.

**Reading and appearance**

| Setting | Variable | Default |
| --- | --- | --- |
| `theme` | `CM_THEME` | `fresh-blue` |
| `site.landing_page` | `CM_LANDING_PAGE` | `home` |
| `reader.html_limit` | `CM_READER_RATE_LIMIT_PER_MINUTE` / `CM_RATE_LIMIT_HTML_PER_MINUTE` | `240` |
| `reader.api_limit` | `CM_RATE_LIMIT_API_PER_MINUTE` | `120` |
| `reader.attachments_limit` | `CM_RATE_LIMIT_ATTACHMENTS_PER_MINUTE` | `300` |
| `search.page_size` | `CM_SEARCH_PAGE_SIZE` | `30` |
| `search.default_limit` | `CM_SEARCH_DEFAULT_LIMIT` | `25` |
| `search.max_results` | `CM_SEARCH_MAX_RESULTS` | `100` |

**Sync**

| Setting | Variable | Default |
| --- | --- | --- |
| `sync.spaces` | `CM_SPACES` | none added |
| `sync.interval_seconds` | `CM_SYNC_INTERVAL_SECONDS` | `3600` |
| `sync.reconcile_interval_seconds` | `CM_RECONCILE_INTERVAL_SECONDS` | `0` |
| `sync.paused` | `CM_SYNC_PAUSED` | `false` |
| `sync.concurrency` | `CM_SYNC_CONCURRENCY` | `4` |
| `sync.detail_backlog` | `CM_SYNC_DETAIL_BACKLOG` | `200` |
| `sync.lookback_seconds` | `CM_SYNC_LOOKBACK_SECONDS` | `3600` |
| `sync.live_doc_refresh_seconds` | `CM_LIVE_DOC_REFRESH_SECONDS` | `900` |
| `confluence.page_size` | `CM_HTTP_PAGE_SIZE` | `50` |

**Notifications, webhooks, accounts**

| Setting | Variable | Default |
| --- | --- | --- |
| `notifications.enabled` | `MIRROR_NOTIFICATIONS` | `true` |
| `notifications.digest_hour_utc` | `MIRROR_DIGEST_HOUR_UTC` | `8` |
| `webhook.enabled` | `CM_WEBHOOK_ENABLED` | `true` |
| `webhook.require_signature` | `CM_WEBHOOK_REQUIRE_SIGNATURE` | `false` |
| `webhook.rate_limit` | `CM_WEBHOOK_RATE_LIMIT_PER_MINUTE` | `60` |
| `accounts.login_token_minutes` | `CM_LOGIN_TOKEN_MINUTES` | `15` |
| `export.personal_spaces` | `CM_EXPORT_PERSONAL_SPACES` | `false` |
| `dashboard.refresh_seconds` | `CM_ADMIN_STATS_REFRESH_SECONDS` | `30` |
| `trash.retention_days` | `CM_TRASH_RETENTION_DAYS` | `30` |

The webhook switches are edited on `/admin/webhooks`, where the cost of each is
spelled out; everything else is on `/admin/settings`.

**Not live, however it looks:** `CM_REQUESTS_PER_SECOND` and `CM_BURST` are
options of the rate limiter's process, so they are read at boot. The source, the
credentials, the database, the blob root, secrets and the sign-in switches are
boot settings too; `/admin/settings` lists them with the variable that sets each.

A save is one transaction: every field of the change and its audit entry commit
together or not at all, so a save that reports an error changed nothing.

## Platform

| Variable | Default | Purpose |
| --- | --- | --- |
| `DATABASE_URL` | – | Postgres connection (required in prod) |
| `SECRET_KEY_BASE` | – | cookies/sessions (required in prod) |
| `PORT` | `4000` | HTTP listen port |
| `PHX_SERVER` | – | set to `true` to make a release serve HTTP |
| `PHX_HOST` | `example.com` | external host for absolute URLs, secure cookies, and the **socket's origin check**: a page served under another hostname gets a 403 on `/live/websocket`, and the parts of the shell that arrive on the socket (who is reading, the space switcher's list, the Watch control) stay empty |
| `POOL_SIZE` | `20` | connections per pool (see [sizing](operations.md#sizing-the-connection-pool)) |
| `POOL_COUNT` | `1` | pools per replica (each has its own queue) |
| `POOL_TIMEOUT_MS` | `15000` | how long a request waits for a connection |
| `ECTO_IPV6` | – | `true` makes the repo use `:inet6` |
| `DNS_CLUSTER_QUERY` | – | DNS-based clustering |
| `LOG_LEVEL` | `info` in a release | the console logger's level: `warning` quiets it, and silences request lines with everything else below it |
| `CM_LOG_REQUESTS` | off in `prod` and `sqlite`, on in dev/test/desktop | a line per request (`GET /spaces 200 in 12.4ms`), `/health` always left out. `1` turns it on in a release, `0` off on a dev server; see [request lines](operations.md#request-lines) |

## Source and sync

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_SOURCE` | see below | `demo`, `http` or `synthetic` |
| `CM_CONFLUENCE_EDITION` | `cloud` | `cloud` or `data_center`. It selects the **client**: Cloud keeps `Confluence.HttpSource` (`/wiki/rest/api`, API token or bearer), Data Center gets `Confluence.DcHttpSource` (`/rest/api` under whatever context path `CM_CONFLUENCE_SITE` names, bearer PAT first, groups by name, DC pagination). Neither module is reachable from the other's configuration |
| `CM_CONFLUENCE_SITE` | – | `https://acme.atlassian.net` (with or without `/wiki`) on Cloud; on Data Center the install's own URL, context path included, e.g. `https://wiki.example.com/confluence` |
| `CM_ATL_EMAIL` / `CM_ATL_TOKEN` | – | Cloud API credentials (Basic when both are set, bearer otherwise) |
| `CM_DC_TOKEN` | – | Data Center personal access token, sent as `Authorization: Bearer`. `CM_ATL_TOKEN` is **not** used in its place: a Cloud token is a credential for a different service, and sending it to a Data Center host is a mistake the mirror does not make for you |
| `CM_DC_USERNAME` / `CM_DC_PASSWORD` | – | Data Center Basic credentials, for an instance that has Basic enabled. A token wins when both are configured |
| `CM_PLUGIN_TIMEOUT_MS` / `CM_PLUGIN_MAX_LENGTH` / `CM_PLUGIN_MAX_REDUCTIONS` | `2000` / `60000` / `5000000` | What a plugin script may spend before the sandbox stops it. `/admin/plugins` shows whatever is configured here |
| `CM_DC_COOKIE` | – | Data Center session cookie, for an instance whose API tokens are switched off. Either `JSESSIONID=…` or the bare value your browser's cookie table shows — an unnamed value is sent under the name `JSESSIONID`. Sent only when no token is configured, and it expires with the browser session it came from |
| `CM_SYNTHETIC_SPACES` / `CM_SYNTHETIC_PAGES` | `10` / `100` | generated spaces, and pages per space, when `CM_SOURCE=synthetic` |
| `CM_SYNTHETIC_BRANCHING` | `10` | children per page in the generated tree |
| `CM_SPACES` | all | comma-separated space keys: naming any makes them the whitelist, and a snapshot then trashes every mirrored space the listing does not contain (see [pulling content](site-admin-guide.md#pulling-content)). `sync.spaces` adds to this list at runtime |
| `CM_REQUESTS_PER_SECOND` / `CM_BURST` | `5` / `5` | client rate limit (token bucket) |
| `CM_HTTP_RETRIES` | `3` | attempts per Confluence request |
| `CM_HTTP_PAGE_SIZE` | `50` | content page size when paginating; `confluence.page_size` changes it at runtime |
| `CM_HTTP_RETRY_BACKOFF_MS` | `250` | first retry delay (doubles per attempt) |
| `CM_SYNC_PAUSED` | `false` | stop reading from the site entirely: runs are refused, queued jobs wait, and every screen says the mirror is paused. The button beside *Sync now* on `/admin` flips it at runtime (`sync.paused`) |
| `CM_BOOTSTRAP_SYNC` | `false` | **read at boot**: the first start against an empty database (no space at all) asks for one snapshot, so a fresh container or a first deployment fills itself instead of waiting for a clock. A database that holds anything is left alone, and so is a paused mirror (`ConfluencePhxMirror.Sync.StartupPull`). Set by `docker-compose.demo.yml` and `docker-compose.site.yml` |
| `CM_SYNC_INTERVAL_SECONDS` | `3600` | gap between scheduled pulls; `0` switches the timer off. `sync.interval_seconds` changes it at runtime, and a new cadence applies from the tick after the one in flight |
| `CM_RECONCILE_INTERVAL_SECONDS` | `0` | scheduled missing-pages check — a verify pass over every space (`0` keeps it on demand, from `/admin/upstream`). `sync.reconcile_interval_seconds` changes it at runtime, and `0` is a number the screen accepts: that is how the pass is switched off |
| `CM_SYNC_LOOKBACK_SECONDS` | `3600` | minimum window for an incremental pull |
| `CM_LIVE_DOC_REFRESH_SECONDS` | `900` | how often a page that moves without its own version is read again. Confluence lets several people edit a **live doc** at once, so its version moves continuously and every move would be a full read, render and detail pass; and a page that **embeds a database, a board or a deck** keeps the same version while the embedded content changes, so nothing in the listing says its copy is stale. The mirror re-reads either at most this often (`sync.live_doc_refresh_seconds`), and a resync on the page means now |
| `CM_SYNC_CONCURRENCY` | `4` | changed pages detailed at once |
| `CM_SYNC_PERSONAL_SPACES` | `false` | mirror personal (`~account`) spaces — every user has one, and it holds their drafts. A mirrored one is still readable only by its owner and by administrators |

Scheduled pulls are incremental: they ask Confluence only for content that
changed since the last run, and pages whose version is unchanged are skipped
without being re-rendered or asked for their attachments and comments. A full
re-read is available on demand — "Re-read everything" under the sync-run table
on the dashboard, which says what it costs and asks before it queues, or
`mix confluence.sync --mode snapshot`; expect it to cost one request per page
when the site is large.

`CM_SOURCE` is explicit when set (`demo`, `http` — `live` is accepted as an
alias — or `synthetic`). Left unset, a configured `CM_CONFLUENCE_SITE` selects
the real REST source and no site selects the demo snapshot, so a deployment
that has credentials never silently mirrors fixtures.

`synthetic` is for measuring, not for readers: it generates spaces and pages
(`CM_SYNTHETIC_*`) and ingests them through the ordinary sync, so a laptop can
be given a mirror large enough for the reader screens to behave the way they do
in production. Generated content is a fixture — the UI labels it as such and it
gets its own database (`..._synthetic`), so it can never be mistaken for a
mirror of a real site. Populate it once, from empty:

```bash
CM_SOURCE=synthetic CM_SYNTHETIC_SPACES=200 CM_SYNTHETIC_PAGES=500 \
  mix ecto.drop && CM_SOURCE=synthetic mix ecto.setup
```

## Accounts and sign-in

| Variable | Default | Purpose |
| --- | --- | --- |
| `MIRROR_AUTO_ADMIN` | `false` (dev/test `true`) | assume an admin, no sign-in |
| `MIRROR_SELF_SIGNUP` | `false` | allow magic-link sign-up |
| `CM_LOGIN_TOKEN_MINUTES` | `15` | magic-link lifetime |
| `CM_ADMINS` | – | seeded administrator e-mails (CSV) |
| `CM_ADMIN_GROUPS` | `confluence-admins` | mirrored groups that grant admin (CSV) |
| `CM_PROXY_AUTH` | `false` | trust the reverse proxy's identity header |
| `CM_PROXY_AUTH_HEADER` | `x-forwarded-email` | header carrying the reader's e-mail |
| `CM_PROXY_AUTH_NAME_HEADER` | `x-forwarded-user` | header carrying the display name |
| `CM_PROXY_AUTH_MEMBERS_ONLY` | `true` | admit only administrators and identities the sync has seen on the mirrored site (the default rule when no policy is named) |
| `CM_PROXY_AUTH_GROUPS_HEADER` | – | header carrying group names the identity provider asserts, e.g. `x-forwarded-groups` (CSV) |
| `CM_USER_POLICY` | – | who may have an account: `new_users_can_read_public_spaces` (alias `allow_all`) or `readers_must_exist_in_confluence` (alias `members_only`) |
| `MIRROR_ALLOW_SITE_DISABLED_READERS` | `false` | let readers Confluence reports as *inactive* read anyway; accounts the site no longer has, and banned accounts, stay out |
| `MIRROR_ALLOW_UNSAFE_IDENTITY` | `false` | acknowledge the three switches above in a production release |

`MIRROR_AUTO_ADMIN`, `MIRROR_SELF_SIGNUP` and `CM_PROXY_AUTH` each hand out an
identity without a sign-in, so they belong to development and to the demo. A
production release that mirrors a real site **refuses to start** with any of
them on: the mistake and the intention look identical from the outside, and the
difference is who can read the mirror — and, because an administrator can empty
the trash, who can delete its content for good. Running the bundled demo in a
release is still allowed without a flag (`CM_SOURCE=demo`); anything else needs
`MIRROR_ALLOW_UNSAFE_IDENTITY=1`.

`CM_PROXY_AUTH` is only safe when the app cannot be reached except through the
proxy.

Who may have an account is a policy, not a switch:
`ConfluencePhxMirror.Accounts.UserPolicy` answers one question — may this arriving
identity become a reader — and knows nothing about what a reader may open. Two
ship: `new_users_can_read_public_spaces` (alias `allow_all`) and
`readers_must_exist_in_confluence` (alias `members_only`, the default).

Which policy applies at which door, how they compose, and what replaces them when
none is named: [routes-auth.md](routes-auth.md#admission-may-this-identity-have-an-account).

## Publishing

For a mirror put on the internet as a documentation site. All of these are off:
a mirror behind its proxy publishes to the people it admitted.
[authorization.md](authorization.md) is the one-screen version of how this and
the permission rule fit together.

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_PUBLIC_SITE` | `false` | a visitor with no account is a reader: a space whose permissions the sync never stored is **closed** to them (open only with an explicit `anonymousAccess` grant), and the shell offers no sign-in. Admitted readers keep the mirror's own reading of a space with no permissions |
| `CM_PUBLIC_SPACES` | unset | comma-separated space keys (`ENG,OPS`) a stranger may read. It **narrows** `CM_PUBLIC_SITE`: that switch still makes a stranger a reader, this says of which spaces, and the synced permissions still decide inside them — the list never grants what Confluence restricts. A page outside the list answers with the 404 an unknown page gets. Case does not matter. Unset means "no list": a public site stays all-or-nothing. A space in the list is **anonymised** (see below) |
| `CM_ANONYMIZE_CONTRIBUTORS` | `false` | no bylines anywhere a stranger can read them: page meta, comments, catalogues, `/people`, the API, the Markdown and site exports, MCP answers. `/admin` still shows them. **A space in `CM_PUBLIC_SPACES` is anonymised whether or not this is set** |
| `CM_EXCLUDE_COMMENTS` | `false` | comments are not published: the page draws no comments section, `Mirror.comments/1` answers none to the exports, the API and MCP, and full-text search neither finds a page through a comment nor quotes one |
| `CM_EMBED_HOSTS` | unset | comma-separated hosts (`youtube.com,player.vimeo.com`) a **widget connector** may be drawn as a frame from. Empty: nothing is embedded and the macro is the address itself. Naming a host covers its subdomains, and the same list is what `frame-src` in the content security policy names, so a frame the mirror drew is never blocked. What is kept is the frame Confluence itself renders, or — where the export leaves the macro unexpanded — the address a **known vendor**'s player is served from (YouTube: `youtube.com/embed/…`, from a pasted `watch?v=…` or `youtu.be/…` link); only the host the frame loads has to be named. The frame carries the site's *origin* as its referrer and never the page's address, because a player may refuse to start with no referrer at all. The variable is what a deployment starts with: the list is editable while the mirror runs, as *Hosts a widget connector may embed* on `/admin/settings` (and so in the desktop tool), and a page keeps the frames it was drawn with until it is synced again. A page in a space a stranger may read is stored **without** the frame, because one copy of a body is served to every reader |

Anonymisation is the default for the public parts rather than a second flag to
remember: forgetting it would publish the identities of exactly the pages meant
for the world. A reader with an account reading the same page keeps what the
mirror always drew, because the question is asked per reader and per page. The
one thing that cannot be per reader is the stored body, so a page in a listed
space — and every page of a deployment with `CM_ANONYMIZE_CONTRIBUTORS` set — is
stored as the rendering Confluence serves somebody who never signed in
(`anonymous_export_view`), which carries no person links and no faces, and its
`contributors`/`user-profile` macros are not drawn either. The sync asks for that
second rendering in the same request, so it costs a rendering per page, not a
round trip.

Three things this cannot promise: a page's **own prose** is not scrubbed (names
in a sentence, a screenshot or an attachment stay); titles, space names and the
recent-changes feed still say which documents exist; and a body can name people
indirectly through editor chrome.

The files the mirror writes follow the page's space for the same reason: a
Markdown or static export of a page in a listed space carries no byline and no
comment authors, because a file is somebody's copy the moment it is written.

The boot log names the spaces it resolved on every start, and warns about a key
that matches no mirrored space. `scripts/fly-deploy.sh --check` prints the list
of the running app before anything ships.

The audience rule, why a public site needs the narrower one, and what the proxy
has to allow: [routes-auth.md](routes-auth.md#public-documentation-sites).

## Webhooks

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_WEBHOOK_ENABLED` | `true` | `false` switches the intake off: every delivery is answered exactly like a path that is not routed (the endpoint's own 404) and nothing is stored, not even the attempt. The reply does not say a webhook endpoint exists |
| `CM_WEBHOOK_SECRET` | – | the secret Confluence signs with; without it no signature can be checked |
| `CM_WEBHOOK_REQUIRE_SIGNATURE` | `false` | `true` refuses deliveries that present no valid signature or token (and answers `503` when no secret is configured). An administrator can override this on `/admin/webhooks` at runtime |
| `CM_WEBHOOK_TOKENS` | – | `receiver=token,…` route-scoped webhook tokens |
| `CM_WEBHOOK_RATE_LIMIT_PER_MINUTE` | `60` | per-client cap on the intake, always on (see [operations.md](operations.md#rate-limiting)); an administrator can override it at runtime |

Unsigned deliveries are accepted by default, and `/admin/webhooks` says so in a
banner until an administrator requires signatures — there or through the
variable. A delivery is stored and audited before its signature is verified, so
the route is metered whatever the reader limits say. Who may call it, and what a
delivery does, are in the [site admin guide](site-admin-guide.md#webhooks).

## Search

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_SEARCH_PAGE_SIZE` | `30` | results per reader search page |
| `CM_SEARCH_DEFAULT_LIMIT` / `CM_SEARCH_MAX_RESULTS` | `25` / `100` | API/CQL default and cap |

## API description

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_API_DOCS` | on in dev/test, off in a release | serve `/api/docs` (the page) and `/api/openapi.json` (OpenAPI 3.1); when off both answer `404` |

## Exports

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_EXPORT_PERSONAL_SPACES` | `false` | include personal spaces in the whole-site static archive (`/admin/export/site.zip`). Off by default: a site archive is a file that leaves the building, and somebody's own space — drafts, notes, half-finished pages — is not part of "the site". One space's own archive is unaffected either way |
| `CM_EXPORT_PREPARED` | `false` | build the whole-site archive into a file before it is downloaded, instead of generating it as it is sent. On, the download says how big it is and a broken download can be resumed; off, nothing is written to disk and a download that stops starts again. Also a setting, on *Admin → Settings* |
| `CM_EXPORT_TMP_DIR` | the operator's data directory | where a prepared archive is written. Not the OS temporary directory: that one the machine empties on its own schedule, and where an archive somebody asked for should not depend on a housekeeping policy. Point it at a mounted volume to keep an archive across a deploy. The files live in `confluence-mirror-exports/` inside it, and that directory is emptied at boot |

## Mail and notifications

| Variable | Default | Purpose |
| --- | --- | --- |
| `MIRROR_NOTIFICATIONS` | `true` | enable e-mail notifications |
| `MIRROR_MAIL_FROM` / `MIRROR_MAIL_FROM_NAME` | `mirror@localhost` / `Confluence Mirror` | sender |
| `MIRROR_MAIL_PAUSED` | `false` | start with the mail queue stopped (editable as `mail.paused`) |
| `MIRROR_DIGEST_HOUR_UTC` | `8` | daily digest hour |
| `MIRROR_NOTIFICATION_WINDOW_SECONDS` | `120` | how long a burst of changes is collected before one message goes out — a sync that changes a hundred pages mails a reader once, not a hundred times. `1` sends each change almost as it comes |
| `CM_MAIL_PER_DAY` | `300` | messages the relay allows in one day — Brevo's free plan is 300. The mirror counts before it sends: a queue that reaches this stops until midnight UTC rather than being refused |
| `MIRROR_MAIL_PAUSED` | `false` | stop the queue without stopping sign-in links |
| `SMTP_RELAY` | – | enables SMTP delivery |
| `SMTP_PORT` | `587` (`2525` in dev) | SMTP port |
| `SMTP_USERNAME` / `SMTP_PASSWORD` | – | SMTP credentials |
| `SMTP_TLS` | `always` | `never` disables TLS |
| `SMTP_AUTH` | `always` | `never` disables authentication |

The relay variables are ignored in the test suite, which keeps Swoosh's test
adapter: exported relay credentials must not turn `mix test` into real mail.

The relay is also a **live setting**: the *Mail server* group on
`/admin/settings` stores it (`mail.relay`, `mail.port`, `mail.username`,
`mail.tls`, `mail.auth`, `mail.from`, `mail.from_name`) and a stored value wins
over the variable — `Mailer.configure/0` rebuilds the adapter configuration at
boot and after every save, so a corrected relay takes effect on the next message
instead of the next deploy. **`SMTP_PASSWORD` is not one of them**: it is read
from the deployment alone, so a secret never lands in this database and in every
backup of it. A password row stored by an older version is ignored.

`mail.paused` stops the queue without losing a message and is the same switch as
the button on `/admin/mail` (see
[operations.md](operations.md#the-mail-queue)). Sign-in links are not queued and
keep working.

The sender is a decision of its own, not the SMTP login: a relay accepts only an
address it hosts or has verified, and that is rarely the account that
authenticates. It is stamped on every message — sign-in links, watchers' updates
and the test message below.

### Sending through Brevo

[brevo-mail.md](brevo-mail.md) is the worked example: which four values Brevo
gives you (server, port, login, SMTP key) plus the verified sender, how they map
onto `SMTP_RELAY`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD` and
`MIRROR_MAIL_FROM`, how to set them as Fly secrets or in compose, and what the
test message reports when something is wrong. Submission port `587`; `465`
(implicit TLS) is not configured.

## Storage

| Variable | Default | Purpose |
| --- | --- | --- |
| `MIRROR_BLOB_ROOT` | `var/mirror` | blob store root for attachment bytes |
| `MIRROR_DB` | `var/catalogue.db` | the catalogue **file** — read only by the SQLite edition (`MIX_ENV=sqlite`, see [deployment.md](deployment.md#no-database-server-one-container-one-volume)); the Postgres releases read `DATABASE_URL` instead |
| `CM_TRASH_RETENTION_DAYS` | `30` | days a deleted space or page waits in the trash before the nightly purge removes its rows *and its attachment files*. `0` switches the purge off, leaving the trash to whoever empties it on `/admin/trash`. Editable at runtime as `trash.retention_days` |
A page the site stopped listing keeps its comments and its files until it is
purged, so without a holding period a mirror of a living site grows by
everything ever deleted. The nightly job removes what is older than the period
and nothing younger; trashing a page never removes anything by itself. See
[site-admin-guide.md](site-admin-guide.md#the-trash).

## Reader rate limits

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_READER_RATE_LIMIT_PER_MINUTE` | – | enables reader limits (alias: `MIRROR_READER_RATE_LIMIT_PER_MINUTE`); **`0` switches every scope off** |
| `CM_RATE_LIMIT_HTML_PER_MINUTE` | the base limit | HTML budget |
| `CM_RATE_LIMIT_API_PER_MINUTE` | half the base limit (min. 1) | JSON and Confluence-compatible API budget |
| `CM_RATE_LIMIT_ATTACHMENTS_PER_MINUTE` | twice the base limit | attachment budget |
| `CM_TRUST_PROXY_HEADERS` | `false` | limit readers by `X-Forwarded-For` instead of the socket address |

Anonymous readers are limited by address. Behind a reverse proxy or load
balancer that address is the proxy's, so every reader would share one budget and
one busy script would throttle the whole site — set `CM_TRUST_PROXY_HEADERS=true`
only when the mirror accepts traffic exclusively from that proxy. Signed-in
readers are always limited by identity, proxy or not.

A throttled browser request answers `429` with a page that names the retry
window (and a `Retry-After` header); API clients get JSON.

Each limit is read per request, so a figure changed on **Admin → Settings**
applies to the next request and needs no restart — and `0`, set there or in the
deployment, switches that scope off. An administrator is never limited: the
screens that carry a limit are the screens a limit throttles, so a figure too
low to read them with would lock out the person who can raise it. The desktop
build ships with all three scopes off — one local window, no sign-in, no API
clients — and a figure set on **Admin → Settings** puts a limit back.

## Themes

`CM_THEME` seeds the palette pair the whole site wears. Readers choose only
`system`, `light` or `dark` — their own cookie. Choosing, declaring and shipping
a theme, with the config keys a site may set, is
[site-admin-guide.md](site-admin-guide.md#themes-and-variants).

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_THEME` | `fresh-blue` | seeds the theme the whole site wears. An administrator changes it on **Admin → Settings**; readers only ever choose `system`, `light` or `dark`. A seeded name the site does not offer stops the release at boot |

## Landing page

Confluence's own *site landing page* is not readable over REST (the admin page
reads that screen over GraphQL with a browser session), so the mirror does not
copy it: `/` is the mirror's own choice.

| Variable | Default | Purpose |
| --- | --- | --- |
| `CM_LANDING_PAGE` | `home` | what a reader sees at `/`: `home` (what changed, the spaces, the labels) or `spaces` (the space directory). An administrator changes it on **Admin → Settings → Site**; a value the mirror does not know is refused when it is saved |

## Development defaults

`config/dev.exs` starts with:

* `CM_SOURCE=demo` (no Confluence credentials needed),
* `MIRROR_AUTO_ADMIN` on, so no sign-in is required,
* `fresh-blue` as the theme, with the variant menu in the header,
* Postgres on `localhost:5432` and smtp4dev on `localhost:2525` — services that
  the repository's `docker compose` file happens to provide for local work.

`config/test.exs` uses Swoosh's test adapter and the blob root
`tmp/mirror_test`.
