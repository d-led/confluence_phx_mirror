# Plugins: the deployment's own rules

The mirror draws a page the way Confluence's own storage describes it, and no
single rule fits every installation. One company rewrites links to its intranet,
a team runs a macro nobody else has, an export wants em dashes turned into two
hyphens. Those are decisions of the *installation*, so they live in a folder
beside it rather than in this source tree.

A plugin is a folder of Elixir scripts. They are read once at boot, run in order,
and cannot reach the file system, the environment, the network or another
process: the host evaluates them in [`Dune`](https://hex.pm/packages/dune), which
applies an allowlist of pure functions (`String`, `Regex`, `URI`, `Enum`, `Map`,
…), a timeout, a reduction budget and a heap limit.
## Where the folder is

| setting | meaning |
| --- | --- |
| `CM_PLUGINS_DIR` | the folder to read |
| unset | `plugins/` beside the application |

A folder that does not exist is not an error — most deployments have none. The
log at boot says what was loaded:

```
2 plugin(s) from /app/plugins: acme (2×html 1×macro), intranet (1×markdown)
```

## The shape

```
plugins/
  acme/                     a plugin, named after whoever wrote it
    html/01-mirror-links.exs
    html/02-external-links.exs
    markdown/01-em-dashes.exs
    macro/drawio.exs
```

The folder inside a plugin is named after the hook it fills, so nothing maps a
folder to a name: `html`, `markdown` or `macro`, and anything else is not run.
Scripts run in plugin order and then by file name, so `01-` and `02-` name their
own order.

**That exact tree is in this repository**, at `examples/plugins/acme`, and the
suite runs every script in it (`test/confluence_phx_mirror/plugins/examples_test.exs`),
so the snippets below are code that is known to work rather than code that looks
right:

```sh
cp -R examples/plugins/acme /path/to/plugins/
```

## The three hooks

A script is an Elixir *expression*: its inputs are already in scope, and its last
value is the answer.

| hook | in scope | answer |
| --- | --- | --- |
| `html` | `html`, `page` | the HTML that becomes Markdown |
| `markdown` | `markdown`, `page` | the Markdown the reader downloads |
| `macro` | `macro` (`name`, `attrs`), `page` | HTML for that macro, or `nil` to leave it |

`page` is a map with `space_key`, `confluence_id`, `title` and — for an export —
`source_url`. The `html` hook is where links and markup are rewritten **before**
conversion, which is what most rules need.

### Rewriting links before Markdown

`examples/plugins/acme/html/01-mirror-links.exs`:

```elixir
Regex.replace(~r{href="https://intranet\.example\.com/([^"]+)"}, html, fn _, path ->
  ~s(href="/intranet/#{path}")
end)
```

### Working on the tree rather than the text

A rewrite that has to *decide* something about an element wants `Floki`, which
the sandbox allows: it parses the page, so "is this an outward link" is a
question about an `href` rather than a regular expression that must not match the
`href` printed inside a code sample.
`examples/plugins/acme/html/02-external-links.exs`:

```elixir
html
|> Floki.parse_fragment!()
|> Floki.traverse_and_update(fn
  {"a", attrs, kids} ->
    case List.keyfind(attrs, "href", 0) do
      {"href", "http" <> _rest} -> {"a", [{"target", "_blank"} | attrs], kids}
      _internal_or_anchor -> {"a", attrs, kids}
    end

  other ->
    other
end)
|> Floki.raw_html()
```

### Drawing a macro

The name is Confluence's own `ac:name`, so the same script answers for a macro
the mirror has never heard of and for one it draws itself:

`examples/plugins/acme/macro/drawio.exs`:

```elixir
case macro["name"] do
  "drawio" ->
    ~s(<figure class="drawio"><img src="/drawio/#{macro["attrs"]["diagram-name"]}.png"></figure>)

  "toc" ->
    ~s(<nav class="ours">a table of contents of the deployment's own</nav>)

  _another ->
    nil
end
```

`nil` means "no opinion", which is what a script about one macro name answers for
every other one. A deployment's answer comes **before** the mirror's own
renderer, so writing a script for `toc` is how an installation prefers its own
table of contents.

### Touching the Markdown

`examples/plugins/acme/markdown/01-em-dashes.exs`:

```elixir
String.replace(markdown, "—", "--")
```

## User macros are already drawn — what is lost is the browser

A **user macro** is not a macro the mirror has to learn. Confluence renders it
itself (Velocity, on the server), so the `export_view` body the mirror stores
already carries its HTML: measured on a Data Center 10.2.22 install, a page
holding `<ac:structured-macro ac:name="mirror-probe">` arrived as the macro's own
`<style>`, its `<div>` and its words, with the parameters substituted.

What a *static* mirror then keeps and drops, verified on that same page:

| the macro emitted | in the mirror |
| --- | --- |
| `<style>`, `<div>`, text | kept — it is the page's content |
| `<script>` | **dropped** — a mirror cannot run it, and half-running a page is worse |
| `<a href="/display/ds">` | the mirror's own `/spaces/DS` |
| `<img src="/download/attachments/<id>/<file>">` | the mirror's own file, when the mirror holds it |

So the answer to "our user macros look wrong" is almost always "they were
interactive": a chart library, a tab strip, a form. Two honest ways out, in this
order:

1. **An `html` hook** that rewrites what the macro emitted into something static —
   a `<noscript>` fallback, a link to the original page, a table instead of a
   chart.
2. **A `macro` hook**, when Confluence itself could not render the macro: a user
   macro with a Velocity error, or one whose methods the strict allowlist (9.0+)
   refuses, arrives as an unknown-macro picture, which is exactly what the hook
   is asked to draw.

The macro's name is Confluence's own `ac:name`, so a hook that names it works for
a user macro and a marketplace one alike.


## What a script may call

The allowlist is Dune's default — `String`, `Regex`, `URI`, `Enum`, `Map`,
`List`, `Integer`, `Kernel`, … — plus the tools for markup
(`ConfluencePhxMirror.Plugins.Allowlist`):

| module | why |
| --- | --- |
| `Floki` | parse, find, walk and print HTML or XML, so a rule can work on a tree instead of a regular expression |
| `Phoenix.HTML` | `html_escape/1` and `safe_to_string/1`, for a title or attribute value put inside markup a script builds |

```elixir
# plugins/acme/html/external-links.exs — every outward link opens a new tab
html
|> Floki.parse_fragment!()
|> Floki.traverse_and_update(fn
  {"a", attrs, kids} ->
    if external?(attrs), do: {"a", [{"target", "_blank"} | attrs], kids}, else: {"a", attrs, kids}

  other ->
    other
end)
|> Floki.raw_html()
```

Everything Dune's default refuses stays refused: `File`, `System`, `Process`,
`Node`, and the side-effecting half of `:erlang`. A script gains the ability to
*understand* markup, not the ability to reach outside the page it was given.

## Trying a script on a real page

`/admin/plugins` is the playground. It lists what the folder holds, and runs a
draft against **one page's own input** — the text the next script in that hook
would receive, built by the same code the sync uses:

| hook | what the draft is given |
| --- | --- |
| `html` | the page's exported body, after the folder's `html` scripts |
| `markdown` | the Markdown the conversion produced, after the folder's `markdown` scripts |
| `macro` | the macro's own `name` and `attrs`, which you type |

The box starts from a log-and-pass-through script: it prints what it was handed
and answers it unchanged, so the first run shows the input and the log with
nothing on the page changing. It is the same script **Generate example stubs**
writes into `<folder>/example/<hook>/01-log-and-pass.exs`, so a draft that turns
out to be worth keeping is a file you have already seen.

A draft therefore runs **last in its hook's chain**: it sees what a script
appended to the folder would see. The box above the answer shows the exact input
it used, the page's facts are beside it, and — unlike a sync, which logs a broken
script and keeps the page — a failure is printed with the compiler's own words
and a line number counted in *your* script, so a wrong `Floki.find/2` argument is
visible in a second rather than after a sync.

Nothing is written: trying a script never touches the folder, and putting it in
place is still copying a file in and re-reading the folder.

### Finding out what a script may call, without the screen

The panel's search answers with functions (`Floki.attr/4`), and clicking one
opens its own documentation and types — read from the module the sandbox is
running (`Code.fetch_docs/1`), so it is the version in force rather than a copy
of the manual.

The same facts are served as JSON for anything that has to ask — the desktop
window, a generator, an editor offering completions — from the same source the
screen uses:

```sh
curl -s -b cookie.txt "http://localhost:4000/admin/plugins/help.json?q=find" | jq
```

```json
{
  "hooks": [{"name": "html", "in_scope": ["html", "page"], "answer": "the HTML that becomes Markdown"}, "…"],
  "allowed_modules": ["Enum", "Floki", "…"],
  "refused_modules": ["Code", "File", "Node", "…"],
  "page_facts": ["space_key", "confluence_id", "title", "source_url"],
  "budgets": {"timeout_ms": 2000, "max_length": 60000, "max_reductions": 5000000},
  "plugins_fingerprint": "9f2c1d…",
  "functions": ["Floki.find/2", "Floki.find_and_update/3"]
}
```

## Changing a script is a change to the content

The set of scripts has a version (`Plugins.fingerprint/0`, shown on the plugins
screen), and it means different things per hook:

| hook | when it runs | what a change costs |
| --- | --- | --- |
| `macro` | while a page is synced | a resync of the spaces it touches — pages are only re-rendered when they change at the site |
| `html`, `markdown` | when a page is exported or read | nothing: the next export uses the new script |

Converted bodies the MCP server holds are keyed by that version, so a cache can
never answer with Markdown made by an older script.

## What a broken script costs

A script that raises, calls a restricted function, or runs longer than its budget
is a *lost rewriting*, never a lost sync: the text it was given goes on to the
next script unchanged, and the reason is logged once.

```
plugin acme failed in html (restricted): ** (DuneRestrictedError) function File.cwd!/0 is restricted — the page was kept as it was
```

A mirror that stopped mirroring because one regular expression was wrong would be
worse than one that drew the page as the site described it.

## Trying a plugin without restarting

`mix confluence.plugins` lists what is loaded and re-reads the folder:

```sh
mix confluence.plugins            # what is loaded now
mix confluence.plugins --reload   # re-read CM_PLUGINS_DIR and say what changed
```

A script's effect on one page can be seen without a sync — the export (`.md` and
`.zip`) runs the `html` and `markdown` hooks each time it is downloaded.
