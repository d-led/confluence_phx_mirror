#!/usr/bin/env bash
# Populate the local Confluence DC with a fixture that exercises the mirror.
#
# What it creates (idempotent — safe to re-run):
#
#   groups   mirror-readers, mirror-restricted
#   users    bdmin (password admin) in mirror-restricted; admin in mirror-readers
#   spaces   MIRROR — readable by both groups
#            LIMITED — readable by mirror-restricted only (confluence-users revoked)
#   pages    home, a rendering gallery (macros, mention, links, code),
#            one page restricted to mirror-readers,
#            one page restricted to mirror-restricted,
#            one with a comment and an attachment,
#            one inside LIMITED
#
# **Confluence will not let an account restrict itself out of read access.** A
# page restriction whose subject set omits the caller is refused
# ("Provided ContentRestrictions evicts current user"), and revoking the
# caller's own space read is refused the same way. So this script leaves the
# acting account listed on every page it restricts, and the reverse direction
# ("bdmin can read, admin cannot") has to be finished by hand: sign in as
# bdmin in a browser and remove admin from LIMITED's permissions.
#
# Authentication: `admin:admin` by default. Confluence 10 ships with Basic auth
# blocked and two-step verification on, so a *fresh* instance needs Basic turned
# back on once — Administration → Authentication methods → Basic authentication
# (or `PUT /rest/basicauth/1.0/config` with {"block-requests": false}, which
# needs a signed-in session or a token). Set DC_TOKEN to authenticate with a
# personal access token instead; that is how the mirror itself talks to a real
# deployment (PAT, or JWT where a shared secret is configured).

set -euo pipefail
cd "$(dirname "$0")"

BASE=${DC_URL:-http://localhost:8090}
API="$BASE/rest/api"

DC_USER=${DC_USER:-admin}
DC_PASSWORD=${DC_PASSWORD:-admin}
COOKIE_JAR=${DC_COOKIE_JAR:-}

if [ -n "$COOKIE_JAR" ]; then
  # A signed-in browser session, exported as a curl cookie jar. Still useful for
  # the one-time switch on a fresh instance, where no password works yet.
  AUTH=(-b "$COOKIE_JAR")
elif [ -n "${DC_TOKEN:-}" ]; then
  AUTH=(-H "Authorization: Bearer $DC_TOKEN")
else
  AUTH=(-u "$DC_USER:$DC_PASSWORD")
fi

SEED_PASSWORD=${DC_SEED_PASSWORD:-Sandbox-Passw0rd!}

curl_json() { # method path [body] -> body on stdout, fails on >= 400
  local method=$1 path=$2 body=${3:-} out status
  if [ -n "$body" ]; then
    out=$(curl -sS -X "$method" "${AUTH[@]}" \
      -H 'Accept: application/json' -H 'Content-Type: application/json' \
      -w $'\n%{http_code}' --data "$body" "$API$path")
  else
    out=$(curl -sS -X "$method" "${AUTH[@]}" \
      -H 'Accept: application/json' -w $'\n%{http_code}' "$API$path")
  fi
  status=${out##*$'\n'}
  out=${out%$'\n'*}
  if [ "${status:0:1}" = "4" ] || [ "${status:0:1}" = "5" ]; then
    printf '%s\n' "$out" >&2
    return 1
  fi
  printf '%s' "$out"
}

# ── preflight ───────────────────────────────────────────────────────────────
who=$(curl_json GET /user/current) || {
  cat >&2 <<'MSG'
The instance refused the credential. If the body said
"Basic Authentication has been disabled on this instance", switch it back on:
  Administration → Authentication methods → Basic authentication
or re-run with DC_TOKEN=<personal access token>.
MSG
  exit 1
}
echo "authenticated as $(printf '%s' "$who" | jq -r .username) on $BASE"
ACTOR=$(printf '%s' "$who" | jq -r .username)

# ── groups ──────────────────────────────────────────────────────────────────
ensure_group() {
  # The Group model needs its `type` discriminator, or the API answers
  # "Could not resolve subtype ... missing type id property".
  curl_json POST /admin/group "{\"type\":\"group\",\"name\":\"$1\"}" >/dev/null 2>&1 ||
    echo "  group $1 already there"
  echo "  group $1"
}
ensure_group mirror-readers
ensure_group mirror-restricted

# ── users ───────────────────────────────────────────────────────────────────
ensure_user() {
  local user=$1 name=$2 mail=$3
  curl_json POST /admin/user "$(jq -nc \
    --arg u "$user" --arg n "$name" --arg m "$mail" --arg p "$SEED_PASSWORD" \
    '{userName:$u, fullName:$n, email:$m, password:$p}')" >/dev/null 2>&1 ||
    echo "  user $user already there"
  echo "  user $user"
}
ensure_user bdmin "Limited User" bdmin@example.com

curl_json PUT /user/admin/group/mirror-readers >/dev/null 2>&1 || true
curl_json PUT /user/bdmin/group/mirror-restricted >/dev/null 2>&1 || true
echo "  membership: admin→mirror-readers, bdmin→mirror-restricted"

# ── space ───────────────────────────────────────────────────────────────────
ensure_space() { # key, name, description
  if curl_json GET "/space/$1" >/dev/null 2>&1; then
    echo "  space $1 already there"
  else
    curl_json POST /space "$(jq -nc --arg k "$1" --arg n "$2" --arg d "$3" \
      '{key:$k, name:$n, description:{plain:{value:$d, representation:"plain"}}}')" >/dev/null
    echo "  space $1"
  fi
}

ensure_space MIRROR "Mirror fixture" "Fixture for the mirror's source tests."
ensure_space LIMITED "Limited space" "Readable by mirror-restricted only."

# ── pages ───────────────────────────────────────────────────────────────────
page_id() { # title, [space key] -> id, empty when absent
  # Listed rather than searched: CQL's title match is exact and Confluence
  # capitalises some titles on save ("home" became "Home").
  curl_json GET "/content?spaceKey=${2:-MIRROR}&type=page&limit=200" |
    jq -r --arg t "$1" \
      '[.results[] | select((.title | ascii_downcase) == ($t | ascii_downcase))][0].id // empty'
}

create_page() { # title, storage html, [parent id], [space key]
  local title=$1 html=$2 parent=${3:-} space=${4:-MIRROR}
  local existing; existing=$(page_id "$title" "$space")
  if [ -n "$existing" ]; then printf '%s' "$existing"; return; fi
  local body; body=$(jq -nc --arg t "$title" --arg h "$html" --arg p "$parent" \
    --arg s "$space" \
    '{type:"page", title:$t, space:{key:$s},
      body:{storage:{value:$h, representation:"storage"}}}
     + (if $p == "" then {} else {ancestors:[{id:($p|tonumber)}]} end)')
  curl_json POST /content "$body" | jq -r '.id // .results[0].id'
}

home=$(create_page "Mirror fixture home" \
  '<p>Home of the fixture space.</p><p><ac:link><ri:page ri:content-title="Rendering gallery" /></ac:link></p>')
echo "  page home ($home)"

gallery=$(create_page "Rendering gallery" \
  '<ac:structured-macro ac:name="info"><ac:rich-text-body><p>An info panel.</p></ac:rich-text-body></ac:structured-macro>
   <p>A mention of <ac:link><ri:user ri:username="admin" /></ac:link> and a link to <ac:link><ri:page ri:content-title="Mirror fixture home" /></ac:link>.</p>
   <ac:structured-macro ac:name="code"><ac:parameter ac:name="language">elixir</ac:parameter><ac:plain-text-body><![CDATA[defmodule M do
  def hi, do: :ok
end]]></ac:plain-text-body></ac:structured-macro>
   <p><a href="https://www.example.com/">external link</a></p>' "$home")
echo "  page rendering gallery ($gallery)"

readers_only=$(create_page "Readable by mirror-readers" \
  '<p>Only members of mirror-readers may read this page — that is admin, not bdmin.</p>' "$home")
echo "  page readable by mirror-readers ($readers_only)"

restricted_only=$(create_page "Readable by mirror-restricted" \
  '<p>mirror-restricted may read this page, and so may the account that made the restriction (Confluence will not let it lock itself out).</p>' "$home")
echo "  page readable by mirror-restricted ($restricted_only)"

files=$(create_page "With a comment and an attachment" \
  '<p>This page carries a comment and a file.</p>' "$home")
echo "  page with comment and attachment ($files)"

limited_page=$(create_page "Page in the limited space" \
  '<p>Only mirror-restricted may see this space.</p>' "" LIMITED)
echo "  page in LIMITED ($limited_page)"

# ── page restrictions ───────────────────────────────────────────────────────
restrict() { # page id, group name
  # The `group` key is singular (the plural is rejected), and the caller has to
  # stay in the `user` section or the whole call is refused.
  curl_json PUT "/content/$1/restriction" "$(jq -nc --arg g "$2" --arg a "$ACTOR" \
    '[{operation:"read", restrictions:{user:[{type:"known", username:$a}],
                                       group:[{type:"known", name:$g}]}}]')" >/dev/null
}

restrict "$readers_only" mirror-readers
restrict "$restricted_only" mirror-restricted
echo "  restrictions: mirror-readers on $readers_only, mirror-restricted on $restricted_only"

# ── a comment and an attachment ─────────────────────────────────────────────
has_comment=$(curl_json GET "/content/$files/child/comment?limit=1" | jq '.results|length')
if [ "$has_comment" = "0" ]; then
  curl_json POST /content "$(jq -nc --arg p "$files" \
    '{type:"comment", container:{id:($p|tonumber), type:"page"},
      body:{storage:{value:"<p>A comment from the fixture.</p>", representation:"storage"}}}')" >/dev/null
  echo "  comment on $files"
fi

has_file=$(curl_json GET "/content/$files/child/attachment?limit=1" | jq '.results|length')
if [ "$has_file" = "0" ]; then
  tmp=$(mktemp -d)
  printf 'sample,value\none,1\ntwo,2\n' >"$tmp/fixture.csv"
  curl -sS -X POST "${AUTH[@]}" -H 'X-Atlassian-Token: no-check' \
    -F "file=@$tmp/fixture.csv" -F 'comment=fixture file' \
    "/rest/api/content/$files/child/attachment" >/dev/null
  rm -rf "$tmp"
  echo "  attachment fixture.csv on $files"
fi

# ── space permissions ───────────────────────────────────────────────────────
grant() { # space key, subject path segment
  curl_json PUT "/space/$1/permissions/$2/grant" \
    '[{"targetType":"space","operationKey":"read"}]' >/dev/null 2>&1 || true
}
grant MIRROR group/mirror-readers
grant MIRROR group/mirror-restricted
grant LIMITED group/mirror-restricted
# Every new space grants read to confluence-users; drop it so LIMITED really is
# restricted. The acting account's own read cannot be revoked here (self-eviction
# guard) — that is the one step left to bdmin's own login.
curl_json PUT /space/LIMITED/permissions/group/confluence-users/revoke \
  '[{"targetType":"space","operationKey":"read"}]' >/dev/null 2>&1 || true
echo "  grants: MIRROR read for both groups, LIMITED read for mirror-restricted only"

cat <<MSG

Fixture ready: $BASE/display/MIRROR

Point the mirror at it (Basic auth, this sandbox only):

  export CM_CONFLUENCE_SITE=$BASE
  export CM_ATL_EMAIL=$DC_USER CM_ATL_TOKEN=$DC_PASSWORD
  mix phx.server

A real deployment uses a personal access token or JWT instead: leave
CM_ATL_EMAIL unset and put the token in CM_ATL_TOKEN.
MSG
