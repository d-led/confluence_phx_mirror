# A local Confluence Data Center to probe against

The mirror reads a Confluence site through its REST API. Cloud answers one shape,
a Server/Data Center install answers another, and several of the routes the sync
depends on exist on only one of them. This stack exists so those routes can be
checked against a real DC, not against documentation.

    docker compose -f deploy/confluence-dc/docker-compose.yml up -d
    open http://localhost:8090

First boot takes 3-6 minutes: the container runs database migrations before it
answers on 8090.

## What a person still does

**The licence.** Confluence will not finish setup without a key. On the setup
screen *Get an evaluation license* pre-fills the server id and posts the key
straight back. That is the only unavoidable step.

**Once per fresh instance: Basic authentication.** Confluence 10 blocks it by
default (`Basic Authentication has been disabled on this instance`) and enables
two-step verification, so a password cannot be used from a script until Basic is
switched back on:

    Administration → Authentication methods → Basic authentication

or, from a signed-in session or a token:

    PUT /rest/basicauth/1.0/config {"block-requests": false}

After that `admin:admin` works for every REST call, **including the admin
endpoints** — no WebSudo is asked for. Everything below assumes it is on.

## Setup order (and the one way to break it)

1. Licence key.
2. **Choose your deployment type** → *Non-clustered (single node)*.
3. The database step arrives pre-filled from `ATL_JDBC_*` → *Next*.
4. **Wait 1-3 minutes.** This creates ~251 tables and is done when
   `select * from confversion` returns a row. Do **not** reload the page and do
   **not** restart the container.
5. *Setup Successful* → create the administrator → start using Confluence.

Breaking step 4 (a reload, or a `docker compose up -d` / `restart` while it runs)
kills the JVM mid-migration. The home directory keeps a Lucene lock and every
later request fails with

    LockReleaseFailedException: Cannot forcefully unlock a NativeFSLock which is
    held by another indexer component: .../confluence/index/write.lock
    ... followed by: Spring Application context has not been set

`stop_grace_period: 2m` keeps a normal shutdown clean. If a setup was interrupted
anyway, `./reset.sh` recovers deterministically: it moves the old home into
`broken-<timestamp>/` *inside* the volume, dumps and re-creates the schema, and
lets Confluence render a fresh `confluence.cfg.xml`. Nothing is deleted, but the
licence goes with the old home (a new install means a new server id).

## The fixture

    ./seed.sh        # no arguments: admin:admin

Idempotently creates: groups `mirror-readers` / `mirror-restricted`; user
`bdmin` (password `admin`) in `mirror-restricted`, and `admin` in
`mirror-readers`; space `MIRROR` (home page, a rendering gallery with an info
panel, code block, mention and links, a page restricted to `mirror-readers`, a
page restricted to `mirror-restricted`, a page with a comment and
`fixture.csv`); space `LIMITED`, readable by `mirror-restricted` only; and the
`read` grants that make those statements true.

**Confluence will not let an account restrict itself out of read access.** A page
restriction whose subjects omit the caller is refused (*"Provided
ContentRestrictions evicts current user"*), and the caller's own space read
cannot be revoked either. So `admin` stays listed on every page it restricts,
and "bdmin can read, admin cannot" has to be finished by signing in as `bdmin`
and removing `admin` from `LIMITED`. The difference in the other direction is
real: `bdmin` cannot read the `mirror-readers` page, and an account in neither
group cannot read `LIMITED` at all.

Verified on this instance: `bdmin` is in `confluence-users` and
`mirror-restricted` only, is refused `/rest/api/admin/*` (403), is refused
`/user/memberof` **even for its own username** — a non-admin credential cannot
read memberships at all, so the sync credential must be an administrator — and
gets **404** on the `mirror-readers` page where `admin` gets 200. That last one
matters: on DC a page you may not read answers 404, not 403, so "404" never
means "deleted".

## Pointing the mirror at it

    export CM_SOURCE=http
    export CM_CONFLUENCE_EDITION=data_center
    export CM_CONFLUENCE_SITE=http://localhost:8090
    export CM_DC_USERNAME=admin CM_DC_PASSWORD=admin   # Basic, this sandbox only
    mix phx.server

`CM_CONFLUENCE_EDITION=data_center` selects `Confluence.DcHttpSource`; Cloud
keeps its own client and is untouched by anything here. A real Data Center
deployment uses `CM_DC_TOKEN` (a personal access token) instead of the Basic
pair — a token wins when both are set.

## What this instance actually answered

On Confluence 10.2.22, with an admin token:

| Call | Result on DC |
| --- | --- |
| `GET /rest/api/server-information` | 200 — `version`, `buildNumber` (absent on older Server builds) |
| `GET /rest/api/space/ds?expand=permissions` | 200 — `permissions.data[]`, subject `{type,name}` / `{type,userKey}` |
| `GET /rest/api/space/ds/permissions` | 200 — flat rows, same subjects; the published `Subject` schema is a stub |
| `GET /rest/api/group?limit=3` | 200 — **`name` only, no id**, so Cloud's `membersByGroupId` path is unusable |
| `GET /rest/api/group/{name}/member` | 200 — users with `username`, `userKey`, `email` |
| `GET /rest/api/user/memberof?username=` | 200 — group names |
| `GET /rest/api/user/list?limit&expand=status` | 200 — whole directory, `status: "current"` |
| `GET /rest/api/user?username=&expand=status` | 200 — **`email` is returned**, plus `username`/`userKey` |
| `GET /rest/api/content/{id}/restriction/byOperation/read` | 200 — same shape as Cloud |
| `?expand=body.anonymous_export_view` | works (it is in every content `_expandable`) |
| Space keys in the path | **case-sensitive**: `/space/DS` → 404, `/space/ds` → 200 |
| Pagination | `start`/`limit` offsets; `_links.next` is an absolute URL built from the server's own base URL |
| `-u user:pass` | **blocked by default**, enabled here via `PUT /rest/basicauth/1.0/config {"block-requests": false}`; admin endpoints then accept it too |
| `POST /dologin.action` | rejected — two-step verification (does not apply to WebSudo or to Basic) |

## Credentials: two roles, never one

| Role | Who | Credential | Configured as |
| --- | --- | --- | --- |
| ingest | the sync reading the site | Basic `admin:admin` here; a PAT or JWT against a real deployment | `CM_ATL_EMAIL` + `CM_ATL_TOKEN`, or the token alone |
| reader | a person using the reader UI or the MCP | the mirror's own account, a session, an API token, or the proxy's forwarded identity | `CM_PROXY_AUTH=true` + `X-Forwarded-Email` |

A reader needs **no Confluence credential**: the mirror decides access from the
permissions it mirrored, not by calling the site as that person. So the MCP does
not have to impersonate anybody, and oauth2-proxy in front of `/api/mcp` only has
to establish *who* is asking — which `ProxyAuth` already does, and `McpAuth`
already accepts, with the ordinary 401 challenge when no identity arrives.

Per-user upstream access is a separate mode, not a fallback: if a deployment
wants requests to reach Confluence as the *reader*, the proxy forwards that
person's own PAT in a header and the client uses it instead of the service
credential. A user-scoped read must never quietly become a service-scoped one.

JWT is per request on DC — the signature covers the method and the full query
string (`qsh`) — so that mode needs a credential hook that sees the request, not
a static `Authorization` value.

## Served under a context path

Many real installs live at `/confluence`, not at the root. Uncomment
`ATL_TOMCAT_CONTEXTPATH` in the compose file, then use
`CM_CONFLUENCE_SITE=http://localhost:8090/confluence`. The client's REST base is
built from `base_url` and does not know that context path today; this is the case
to watch.

## JWT

Confluence DC also accepts JWTs signed with a shared secret. Unlike a PAT the
token is per request (see *Credentials* above), so that mode needs a
request-aware credential hook. A PAT stays the simpler default; JWT is the mode
to build when a deployment asks for it.

## Resetting

    ./reset.sh                                       # keep the volumes, start over
    docker compose -f deploy/confluence-dc/docker-compose.yml down -v   # remove them
