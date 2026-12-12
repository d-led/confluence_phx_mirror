# Performance testing

Two questions, two harnesses. The reader screens must stay **bounded** — a page
view must cost a fixed number of statements and a fixed number of bytes, however
large the mirror is — and the server as a whole must hold up under **concurrent
readers**. The first question is answered by a test suite you can run in CI; the
second by a load generator pointed at a running mirror.

Neither is a benchmark you "just run": a busy host, a shared Postgres and a
development server with a code reloader all change the numbers. What follows is
what to set up, how to run it, and how to read what comes out.

One question, one entry point. Every script below sets up what it needs, refuses
to guess a database or a size, and prints the number to read; the sections after
this explain them.

| the question | the entry point |
| --- | --- |
| does a screen stay bounded — statements, bytes, milliseconds? | `scripts/profile.sh [reader\|admin\|all] [--size WxH] [--cpu]` |
| how many readers does a **release** answer? | `scripts/capacity.sh [--rates "100 200"] [--duration 60s]` |
| does a server that is already up hold as readers arrive? | `scripts/load-test.sh smoke`, `RPS=300 scripts/load-test.sh throughput`, `hey -c 50 -n 500` |
| is the search path faster after a change? | `MIX_ENV=dev mix run scripts/bench/search_bench.exs` |
| one directory or fan-out, for an archive of a million files? | `mix run --no-start scripts/bench/archive_layout_bench.exs` |
| did coverage or complexity regress? | `scripts/quality.sh [--fast\|--no-tests]`, `mix complexity` |

* budgets in the suite: `test/confluence_phx_mirror_web/scale_test.exs`, run by
  `scripts/profile.sh`
* capacity: `scripts/capacity.sh` (builds, starts and stops the release) and
  `scripts/load-test.sh` (against a server already running)
* load generator: `k6-load-tests/reader.js`, `hey`
* sample data: `ConfluencePhxMirror.Confluence.SyntheticContent` and
  `ConfluencePhxMirror.Confluence.SyntheticSource`
* the loop itself: [how an improvement is made](#how-an-improvement-is-made)

## Where the data comes from

Both harnesses need a mirror that is big enough to show the shape of a read.
Nothing in the repository ships one: `CM_SOURCE=demo` is a dozen pages, and a
page view that quietly loads a whole space looks exactly like a fast one at that
size.

`ConfluencePhxMirror.Confluence.SyntheticContent` generates content from an
index: spaces, a page tree of `branching` children per page, prose, bylines,
labels, versions and timestamps. The same documents feed two writers:

| writer | built for | how the rows arrive | cost |
| --- | --- | --- | --- |
| `ConfluencePhxMirror.Confluence.SyntheticSource` | a running server, and any test of the sync itself | `Sync`, exactly like a Confluence site: one page at a time, rendered and indexed | ~4 ms per page, so 30 000 pages is about 12 minutes |
| `ConfluencePhxMirror.Synthetic` (test support) | the scale suite | `insert_all` batches of the rows a snapshot would have written, local ids assigned up front so the tree resolves at insert time | ~6 min for 1 000 000 pages |

The fast writer is not a second implementation of ingestion: it maps documents
through `Sync.page_attrs/1` and `Sync.search_text/4` — the functions the real
pipeline uses — and
`test/confluence_phx_mirror/confluence/synthetic_source_test.exs` asserts that a
sync of a small generated site and the fast fixture produce the same rows,
including the searchable text. If you change the generator, that test is what
keeps a benchmark honest.

The prose is generated but *readable*, and different pages say different things
(rotated subjects, tools, metrics, risks), so full-text search ranks and
snippets a fixture the way it would rank a real wiki. A fixture whose pages were
only findable by title would make search look like it works when it does not.

### From a real Confluence site

Generated content exercises the mirror; it cannot exercise `HttpSource`. To
measure pagination, retry and rate-limiting against a real Cloud instance, a
free site is enough — [rewind-community's test data
generator](https://github.com/rewind-community/confluence-test-data-generator)
writes spaces and pages through the REST API. `scripts/tooling/fill-confluence.sh`
wraps it with the parts that matter for a real site — chunks, a storage-safe
default, and a cleanup that removes everything it made.

```bash
# Plan first: prints what it intends to create, writes nothing.
CONFLUENCE_GENERATOR=~/src/confluence-test-data-generator \
  scripts/tooling/fill-confluence.sh --pages 2000 --dry-run

# Then fill. ~1.2 pages/s, so 2 000 pages is half an hour.
CONFLUENCE_GENERATOR=~/src/confluence-test-data-generator \
  CM_CONFLUENCE_SITE=https://acme.atlassian.net \
  CM_ATL_EMAIL=you@acme.com CM_ATL_TOKEN=... \
  scripts/tooling/fill-confluence.sh --pages 2000

# Delete every space it made (permanent, no trash).
scripts/tooling/fill-confluence.sh --cleanup
```

The script works in chunks because the tool checkpoints per *phase*: a crash
during the page phase otherwise loses every page that run made. It passes
`--content-only` because pages are unlimited text while the free plan's 2 GB is
file storage — attachments are what would cross it. The chunk number is part of
the six-character space key (the generator truncates the prefix), so
`--cleanup` walks the chunk prefixes and removes each one.

Budget it as an unattended job: **~1.2 pages a second**, the same at concurrency
5 and at 10 — the ceiling is the API, not the client — so 100 000 pages is a day,
not an hour.

Mirroring is the other half of the job: the sync runs at **2.9 pages a second**
at `CM_REQUESTS_PER_SECOND=10`, bound by the request budget rather than by
Postgres, so a first snapshot of 100 000 pages is about ten hours (and watch for
`429`s before raising the budget).

What Confluence charges is documented rather than secret: a **points-based
hourly quota** — 65 000 points an hour in the default global pool, reset at the
top of each UTC hour, a page read costing 2 — plus **burst limits per second**,
enforced independently and not published as a number. The quota covers Forge,
Connect and OAuth apps, and the page adds that **API-token traffic is not
affected by this change**: it stays governed by the burst limits alone. Measured
on a free site, 150 parallel reads — about 95 a second — drew no throttling and
no `X-RateLimit-*` headers at all, so `CM_REQUESTS_PER_SECOND` is a politeness
setting, not a ceiling. A `429` carries `Retry-After`, which the client waits out
instead of racing it with its own backoff.

Two things that surprise a reader on real data: page URLs carry a slug, so
`/spaces/KEY/pages/ID` answers 302 to the canonical URL — point a load generator
at `_links.webui` from the REST listing, which is what `reader.js` does; and the
generator writes lorem ipsum, so a search for a word from *your* site measures the
old pages only. Search for a word from the generated bodies instead.

## Starting a server on specific test data

Generated content is a fixture, so it gets its own database
(`confluence_phx_mirror_dev_synthetic`) and its own `CM_SOURCE`. A real mirror's
database is never touched, and nothing here can be mistaken for mirrored
content.

```bash
# 1. Build a mirror of 100 spaces × 300 pages (30 000 pages, about ten minutes).
CM_SOURCE=synthetic mix ecto.drop
CM_SOURCE=synthetic mix ecto.create
CM_SOURCE=synthetic mix ecto.migrate_all
CM_SOURCE=synthetic CM_SYNTHETIC_SPACES=100 CM_SYNTHETIC_PAGES=300 \
  CM_SYNTHETIC_BRANCHING=10 mix confluence.sync --mode snapshot

# 2. Serve it. Two settings decide whether you measure the mirror or a guard rail:
#    the reader rate limit would turn a load test into 429s, and a scheduled pull
#    would compete with the readers.
CM_SOURCE=synthetic CM_READER_RATE_LIMIT_PER_MINUTE=600000 CM_SYNC_INTERVAL_SECONDS=0 \
  POOL_SIZE=20 mix phx.server
```

The sizes come from `CM_SYNTHETIC_SPACES`, `CM_SYNTHETIC_PAGES` and
`CM_SYNTHETIC_BRANCHING`; every variable is listed in
[configuration.md](configuration.md#source-and-sync). `mix ecto.setup` instead
of the three migration steps also works — it seeds from the configured source.

Two traps worth knowing:

* **A re-sync does not re-render.** The generated version of a page depends only
  on its index, so after changing the generator a snapshot sync finds every page
  unchanged and keeps the old bodies. Drop the database and sync again.
* **Drop with no server running.** Postgres refuses to drop a database other
  sessions are attached to. Stop `mix phx.server` first (`pkill -f "phx[.]server"`),
  or `pg_terminate_backend/1` the sessions.

`GET /api/v1/stats` is the quick check that the data you expect is loaded
(`pages`, `spaces`, `attachments`) before a single number is measured.

## Part 1: reader budgets in the suite

```bash
scripts/profile.sh                        # the reader screens, 150 × 1 000 pages
scripts/profile.sh --size 20x300          # the same screens, cheaply, while working
scripts/profile.sh admin                  # the administrator's screens
scripts/profile.sh all --size 15x1000     # a third of the default
scripts/profile.sh reader --cpu           # plus cprof and eprof of a page view
```

The script owns the four things a run must get right, so a reader does not have
to: its own database (`MIX_TEST_PARTITION=scale`, created and migrated if it is
missing), the sizes (`--size`), which file to run (`reader`/`admin`), and the
exit status (a broken budget fails it). What it does underneath, when you want a
step of it by hand:

```bash
mix setup                                            # once: databases and demo content
MIX_TEST_PARTITION=scale mix test --only scale       # 1000 spaces × 1000 pages

# While working, a cheaper size:
CM_SCALE_SPACES=20 CM_SCALE_PAGES=1000 MIX_TEST_PARTITION=scale mix test --only scale

# One case, plus cprof (call counts) and eprof (time per function) of a page view:
CM_PROFILE=1 MIX_TEST_PARTITION=scale mix test --only scale \
  test/confluence_phx_mirror_web/scale_test.exs

# The administrator's screens, same fixture:
CM_SCALE_SPACES=20 CM_SCALE_PAGES=100 MIX_TEST_PARTITION=scale mix test --only scale \
  test/confluence_phx_mirror_web/scale/admin_scale_test.exs
```

`scale_test.exs` pins a reader's screens; `scale/admin_scale_test.exs` draws
every admin LiveView over the same fixture and pins what a page costs — the
dashboard 39 statements, the settings screen 7, and so on — after a warm-up,
because the first screen of a run pays for the templates it compiles. A LiveView
route is drawn twice (the request, then the socket), but the budget is the
page's total: the split between the two halves moved by two statements when the
run had warmed something, so a per-half number would describe the run. Every
count held still between a 1 000-page fixture and a 10 000-page one, which is
the property the budgets stand for — a count that moves with the content is a
screen reading its whole table.

The report prints the wall time and the response size beside the count, and for
any screen over 100 ms it adds the split and the three statements that time went
into:

```
    /admin/identities                  19 statements, 101 ms, 43.9 KB
        the page request 47 ms; in the socket: mount 47 ms, render 1 ms
        22 ms  SELECT s0."account_id", max(s0."display_name"), count(*) OVER () ...
```

The count says a screen does not ask too often; only the stopwatch says whether
the plan reads the table — see
[the screens that counted the whole table](#the-screens-that-counted-the-whole-table-2026-12-11).

The split is LiveView's own `[:phoenix, :live_view, :mount]` and `[:render]`
spans, plus a timed `get/2` for the request that paints the page. The three
numbers are not the total: a screen that loads in `handle_params`, or a periodic
tick that lands while the socket connects, is outside both spans — `/admin`
reports 26 + 32 + 1 against 125 ms, and the difference is the dashboard's own
15-second `:progress`/`:stats` timers and the harness. Read the split as "is the
template the cost?" (render 1 ms says no) rather than as an accounting of every
millisecond.

The suite is tagged `:scale` and excluded from `mix test`; `MIX_TEST_PARTITION=scale`
gives it its own database (`confluence_phx_mirror_testscale`) so it cannot
collide with another run. Everything is written inside one sandbox transaction
and rolled back, so a run leaves no rows behind.

### What it prints

```
  a deep page
    3.85 ms median, 5.35 ms worst, 48.1 KB
    16 queries, 3.24 ms in SQL
      1× 0.51 ms  SELECT p0."id", p0."space_id", p0."parent_id", ...
      1× 0.23 ms  SELECT p0."id", p0."confluence_id", ...
      ...
```

Read it against the question each line answers:

| line | question |
| --- | --- |
| `N queries` | is the read bounded? This is the number a regression breaks — it is exact, and it does not move with the size of the mirror |
| `… ms in SQL` | how much of the request is the database? If this is most of the total, the fix is a query or an index |
| statement list | one line per distinct statement, with its count. `3×` of the same statement is an N+1; a statement the screen has no business running is a missing `preload` or an unneeded one |
| median / worst | what a reader feels. Reported, never asserted |
| KB | the size of the response. A screen that carries the whole space shows up here before it shows up in the timings |

`test/confluence_phx_mirror_web/query_budget_test.exs` does the same thing over
the demo snapshot on every `mix test`: same measure, small data, so a change that
adds a query per row fails immediately rather than at scale.

### How to read a regression

1. **Statements grew** → compare the statement list with the last one. A
   repeated statement is an N+1 (a `preload` that disappeared, a predicate asked
   per row); a new statement is an extra lookup a screen did not need.
2. **Bytes grew** → something is listing more than a window: a whole space, every
   space, every tag. The fix is a bounded list plus a link to the catalog that
   pages in the database.
3. **SQL time grew, statements did not** → look at the statement itself with
   `EXPLAIN (ANALYZE)` on the same data. At scale the usual answer is a missing
   index (see `pages.updated_at`, added for `Mirror.Counters`) or an aggregate
   over the whole table that belongs in `Mirror.Counters`, which computes
   content-derived totals once per version instead of once per request.

Budgets are ceilings that only go down: when a change makes a screen cheaper,
lower the number in the test in the same commit.

### Profiling with eprof and cprof

`CM_PROFILE=1` runs `:cprof` (how often each function is called) and `:eprof`
(how much time it spends) over one page view. Use `cprof` when you suspect a
function is called far more than the work needs, `eprof` when the milliseconds
are somewhere unexpected. Both are in Erlang's `:tools` — no dependency, and they
work on a release node through a remote shell. Neither writes a file.

`:fprof` is the third tool and the one that does: its trace is written as
`fprof.trace` in the working directory and on a page view that is tens to
hundreds of megabytes (114 MB the one time it was reached for here), so point it
at a scratch directory rather than the checkout. It answers questions `eprof`
cannot — who *called* the expensive function — which is why it is worth the file.

## Part 2: load against a running server

With a server up on generated data (`POOL_SIZE` and the rate limit raised, no
scheduled pull), the two generators to reach for are `k6` for a reader journey
and `hey` for one endpoint at a time.

```bash
# Capacity, done properly: build and start a release, raise the rate, stop it.
scripts/capacity.sh                            # 100, 200, 350, 400 rps
scripts/capacity.sh --rates "400 800" --duration 30s

# Against a server that is already up: does it hold as readers arrive?
scripts/load-test.sh smoke        # 2 VUs, 10 s: is anything broken?
scripts/load-test.sh 200          # ramp to 200 VUs for 3 minutes
RPS=300 DURATION=60s scripts/load-test.sh throughput

# One endpoint, 50 readers, 500 requests, with the latency distribution.
hey -c 50 -n 500 http://localhost:4000/
hey -c 50 -n 500 "http://localhost:4000/search?q=schema+migration"
```

`capacity.sh` sets up what a capacity run must get right, because each of these
was a measurement that lied before it was fixed: `LOG_LEVEL=warning` (a request
line per request is a measurable cost), the sync off and the reader rate limit
raised, `CM_CONFLUENCE_SITE` (a host that resolves to no mirrored site is `404`),
and `MIRROR_AUTO_ADMIN` with the acknowledgement (a release refuses k6's content
discovery through `/wiki/rest/api/*` anonymously, `401`). It also picks the
database the dev server would use for that site, waits for `/health`, and stops
the release with `kill -TERM` — `bin/<app> stop` wants the release's own cookie.

`k6-load-tests/README.md` documents the profiles, the thresholds and what load
testing found on this repository before the reader work; the numbers in the next
section are the current ones.

### Reading a load report

* **Requests/sec** is throughput; **average** and **p95** are what one reader
  waits. They move in opposite directions as you add concurrency: read both.
* **A p95 far above the average** means queueing, not slow code: some requests
  wait for a connection from the pool, the BEAM scheduler, or a lock. Compare
  `-c 1` with `-c 50` on the same URL — if one reader is fast and fifty are not,
  the request is fine and the *capacity* is the problem.
* **429s** are the reader rate limiter, not the mirror: every `k6` VU shares one
  client IP, and the default allows 240 HTML requests a minute, so even one
  `hey -n 500` trips it. A run that reports a suspiciously flat 700 rps at 70 ms
  is usually measuring the limiter's 429s — check the status distribution before
  believing a number. Raise `CM_READER_RATE_LIMIT_PER_MINUTE` for the run.
* **500s with queue time** are the connection pool: `POOL_SIZE` sets how many
  statements can be in flight. `POOL_SIZE` is per replica and must fit Postgres'
  `max_connections` across all of them ([operations.md](operations.md)).
* **Timeouts and wild p99s with low CPU** usually mean the host is busy — another
  server, a test suite, a browser. Check the load average before believing a
  number; never run the suite and a load test at the same time.

Everything above is measured on a development server, which compiles on the fly
(CodeReloader), annotates every HEEx node (`debug_heex_annotations`) and runs
Tailwind/esbuild watchers. A release is meaningfully faster; compare releases to
releases and development to development.

## How an improvement is made

Six steps, in this order, because each is what keeps the next one honest. This is
the loop the sections below were written from — the rejections included.

1. **Name the symptom as a number.** "The page is slow" is not one; "28
   statements and 15-19 ms in-process" is. Statements first: they are exact,
   they do not move with the size of the mirror, and a budget can hold them.
   Bytes second, because a screen that lists too much shows up there before it
   shows up in a stopwatch. Milliseconds last, reported and never asserted.
2. **Find where the cost actually is** before changing anything. The statement
   list gives the *shape* — a repeated statement is an N+1, a statement the
   screen has no business running is a missing or an extra `preload`.
   `scripts/profile.sh --cpu` gives calls and time per function. `EXPLAIN
   (ANALYZE)` on the same data gives the plan. Reading the code and guessing is
   the expensive way: the page index rebuilt for every page
   ([here](#the-page-index-was-rebuilt-for-every-page-2026-12-11)) and the
   directory aggregate asked per mention
   ([here](#a-mention-asked-the-directory-who-somebody-is-2026-12-11)) are both
   invisible in a rendering profile, and each cost thousands of statements a run.
3. **Change one thing.** Two changes in one measurement cannot be attributed.
4. **Re-measure the same way.** Same fixture, same size, same script, same kind
   of server. A different size, a cold plan cache, or the suite running beside
   the measurement is a different experiment.
5. **Decide with the noise floor in view.** On this laptop, differences under
   about 2 ms are not measurable in a single run; five medians of eleven runs,
   or interleaved A/B rounds in one process, are what settle one. If it is not
   measurable, revert it — an unmeasured "improvement" is a maintenance cost
   with no number behind it. Two renderer changes in this document were reverted
   for exactly that reason.
6. **Guard it, then record it.** Lower the budget in `scale_test.exs` (or
   `query_budget_test.exs`) in the same commit, so the shape cannot come back
   unnoticed. Then add the before and after, the rig it was measured on, and
   what was rejected to [What it measured](#what-it-measured), in the format the
   entries there already use. A change with no budget change is a change the
   next agent can undo for free.

Two rules decided several of the entries below:

* **A cache that outlives the request is a permission question first.** A bundle
  keyed by the reader's identities and groups may be kept; the same bundle keyed
  by page id may not.
* **Move work, do not hide it.** Reading a value the request already had is a
  win; computing it later, or in a socket, moves the cost to another screen.

| the number that moved | what it usually means | where to look |
| --- | --- | --- |
| statements grew | an N+1, or a lookup a screen did not need | the statement list, then `preload`/`assoc` |
| SQL time grew, statements did not | a plan that reads the table: missing index, aggregate | `EXPLAIN (ANALYZE)`, `deploy/postgres-tuning.conf` |
| bytes grew | an unbounded list | the template's list, and the catalog that should page it in the database |
| median fine, p95 high | a queue, not a query | `scripts/capacity.sh`; the pool, the schedulers, host load |
| in-process fast, the server slow | it was never the code | `scripts/capacity.sh` on a release before and after |

## What it measured

Two kinds of number. **Statement counts are budgets the suite enforces** —
`query_budget_test.exs` over the demo snapshot on every `mix test`, and
`scale_test.exs` with a thousand spaces behind it. **rps and p95 are one
machine on one day**, concurrent readers: shapes to compare against, not
capacities.

| screen | statements (pinned) |
| --- | --- |
| a page view | 3 (an administrator and a reader alike) |
| space landing (`/spaces/:key`) | 13 |
| space overview (`/spaces/:key/overview`) | 11 |
| home page | 9 |
| search (`q=rate`) | 16 |
| people directory | 6 |

The landing is the space's home page, so it pays for a page view plus the
space's own chrome; a page view on its own is the three the controller spends —
the content version, the request's own reader, and the page. The reader's rail
and the compact readers badge are two mounts of `PagePresenceLive` and ask
nothing on the request path.

Throughput is not in this table, because a load figure dates the machine it ran
on. Run `scripts/load-test.sh` to compare a change; the statement counts are the
contract.

`k6`'s 200-reader journey over the same content is the profile to compare a
change with — run it rather than trusting a stored number. (The harness fetches
page URLs directly; it used to follow a redirect first, which cost every page
sample a second round trip.)

Statement counts do not move with the size of the mirror; response sizes move a
little (a wider branch, more text); timings move with the data the way the
*queries* allow. Two things still scale: search, because `ts_rank_cd` scores
every match before it can sort them (a design question, not a query to trim),
and the first home page after a sync on a cold cache, which a sync now warms.

Those two are now measured warm rather than asserted: at 40 000 pages
(200 × 200) a page view answers in **2.6 ms**, the home page in 5.3 ms, a space
catalog in 9.2 ms — and search of a word every page carries in **175 ms**. They
were re-measured after the index work of the same day and came back on the same
statements (4, 4, 8) and the same times, which is what "an index changes the plan,
not the read" should look like; search moved between 175 and 236 ms across runs,
which is the machine, not the query (see below).

Search's cost follows the *matches*, not the mirror: those 40 000 matches are
about 4 µs each, while the local 130 000-page mirror answers a seven-match word
in **5.5 ms** (`Bitmap Index Scan on pages_search_vector_index`, 3.5 ms of heap
visits, 1.2 ms of index). So a pathological word — a stop word in a search that
does not strip them — is the expensive case, and the mirror being large is not.
Nothing else on these screens comes within a factor of ten of the pathological
case, which is why the next step there is a decision (rank every match, or rank a
window and let "best" mean "best among the newest N") rather than a trim.

### A filtered window needs its own index

`ORDER BY external_updated_at DESC LIMIT 6` narrowed to one space reads as free
and is not. With only `pages(external_updated_at)` to walk, Postgres scans the
index backwards across the whole mirror and throws away every row in another
space, so the cost follows the table and not the space — and on the demo
snapshot, where one space is most of the mirror, the plan looks fine. At 60k
pages the space overview's recent list discarded 57,200 rows (237 ms, 57,916
buffers) to return six; the same query on a copy of that table carrying
`pages(space_id, external_updated_at DESC)` took 0.6 ms and 9 buffers. Every
filtered "newest first" list wants the filter and the ordering in one index;
the global index stays, because the home page's recent changes ask across every
space. `explain (analyze, buffers)` on the exact statement is the check — a plan
whose `Rows Removed by Filter` is the size of the table is the smell.

### The screens that counted the whole table (2026-12-11)

The admin suite pins *statements* per screen, and those held still from 1 000 to
10 000 pages — but it also prints the wall time, and at 40 000 pages four screens
were 10–25× their neighbours: `/admin` 152 ms, `/admin/spaces` 184–223 ms,
`/admin/identities` 187–260 ms, `/admin/trash` 247–278 ms, against 10–24 ms for
every other admin screen. Statements flat, time growing: that combination means a
plan is reading the table, not that a screen asks too often. The report now names
the three most expensive statements of any screen over 100 ms, and it named
these:

| screen | what it asked | before | after |
|---|---|---|---|
| `/admin/trash` | `count(*)` and the listing, `deleted_at is not null` | 35 ms, 10 174 buffers (to find nothing) | **0.004 ms**, 1 buffer |
| `/admin/spaces` | distinct spaces holding a live page | 150 ms | **1.9 ms** |
| `/admin/spaces` | 20 spaces with their page counts | 80 ms | **6.6 ms** |
| `/admin/identities` | `group by author_account_id` over every page | 215 ms | **17 ms** |

Two of those were indexes nobody had, because the column that filters them is
`null` for nearly every row: `deleted_at is not null` is the trash and nothing
else, so an index on that slice is empty when the trash is.
`pages(space_id) where deleted_at is null` answers "does this space hold a live
page" index-only instead of by walking the heap, and
`pages(author_account_id, author_name)` answers "who does the content name" from
1 MB rather than from 130 056 heap rows — a mirror's author ids repeat, which is
why that index compresses.

The other two were queries asking a *per-row* question with an aggregate over
everything: `spaces_by_last_sync` summed every page in the mirror to put a count
beside twenty spaces, and `count_mirrored_spaces` counted distinct spaces over a
join with every page. Both now ask once per space — an existence probe, and a
count inside the SELECT of the window — which is also why they shrink with the
window instead of with the mirror. The rule for which spaces the list shows was
the join's accident (`is_nil(p.deleted_at)` is true for a missing row, so a space
with no pages survived the join and one whose pages are all trashed did not);
it is written out now, and `spaces_by_last_sync_test.exs` pins it.

The third was a screen asking its own expensive question twice: `/admin/identities`
wanted a page of people *and* how many there are, and each was the same group-by
over every page, so a page visit read the pages four times (twice per draw). Both
questions now ride in one statement — `Mirror.people_page/1` puts the total in the
page as `count(*) OVER ()`, which counts the rows of the whole grouped set — and
the screen went from 23 statements to 19, with the aggregate running twice per
visit instead of four. A page past the end carries no rows and therefore no total,
so that one case asks the count on its own.

What is left on those screens is not a scan. Trash and spaces are flat between a
1 000-page fixture and a 40 000-page one (13 → 14 ms, 19 → 20 ms).
`/admin/identities` is 101 ms at 40 000 pages, all of it in its two loads (request
47 ms, socket mount 47 ms; render 1 ms) — the fixture's 40 000 pages are not a
real mirror's few hundred people, so this is the fixture's shape twice, not a
plan. `/admin` is the one number here that is not the screen: 125 ms measured, of
which the request (26 ms) and the mount (32 ms) are 58 and its most expensive
statement is 6 ms — the rest is the dashboard's own fifteen-second
`:progress`/`:stats` ticks landing while the socket connects, which is why the
same run reports 125 and 214 ms on different attempts. Its thirty-nine small
statements are still worth folding into one per card rather than one per number;
that is a candidate, not a defect.

### A catalog reads the fields it draws (2026-12-11)

The browse screens selected whole page rows — `from(p in Page, …)` with no
`select`, which is every column a page has, including `body_storage` and
`body_text`. A row draws a title, a kind, a status, an author, a date, its
labels and, on the blog card only, one line of the post's own text.

Interleaved A/B over one space of 200 pages carrying 5.1 kB of text each, 30
rounds alternating so the machine's load lands on both arms:

```
                        median   one page of 50 rows in memory
whole rows              4.20 ms   405 KB
the fields a card draws 1.93 ms    36 KB
```

On the 173 MB mirror the same page of rows (51 of them, the extra one is how
`more?` is decided) moved 30 kB of row data to answer 7 kB of fields; the
load-test spaces there carry small bodies, and a real space's row is ~1.9 kB of
which almost all is body.

So `Catalog.contents/2`, `pages_with_label/3`, `pages_by_author/3` and
`attachments/2` select the fields their cards draw. The blog card's excerpt is
the one body a list shows, and it is cut **in the database** —
`substr(body_text, 1, 280)`, which both stores have — rather than slicing a
whole body in Elixir. The page a file hangs off is drawn the same way: the
attachments catalog preloaded each row's page *and its space*, two joins' worth
of whole rows for a title and a link.

Two consequences worth knowing:

* A catalog row is a **map**, not a `%Page{}`. `id` and `space_id` stay because
  the caller filters the window by the reader's permissions
  (`Authorization.readable_pages/2`), and `space_key`/`space_name` ride along
  because a label or an author is the one list that spans spaces — a row has to
  name its own space for the link. `page_list` takes the key from the row when
  the screen did not pass one for the whole list.
* The label screen and the blog card read `excerpt`; the blog card renders 260 of
  the 280 characters the query kept, the label card 160. `catalog_live_test.exs`
  holds the blog to "a line of the post's own text, and not the rest of it", and
  `page_controller_test.exs` holds a label to linking each row into its own
  space.

What is left on these screens is the *counting*, not the rows: a space overview
counts attachments and labels over the whole space (3.6 ms and 3.2 ms on 200
pages, and it grows), and the space catalog's own page read is now 1.9 ms of a
25-90 ms screen — the rest of that screen is the shell and the tree.

The same shape turned up in two more places, both of them lists of the last few
pages that moved (`Mirror.recent_pages/1`, read by the search screen's empty
state and by the dashboard): whole rows and a `preload(:space)` for six or eight
cards. Eight rows of that read were **36 kB** on the 130 000-page mirror and came
with a second statement for the spaces; the fields the cards draw are **1 kB**,
with the space key in the same join.

### The change feed reads its cards too (2026-12-12)

The two screens that list the newest changes — the home page's "Latest changes"
and `/recent` — were the last readers of `Catalog.recent/2`, i.e. whole page
rows with `body_storage` and `body_export`, to draw a title, a space, a kind, an
author and an age. `Catalog.recent_cards/2` is the same readable query and the
same window with the cards' projection, plus the version number the "created"
mark needs. `/recent`'s excerpt is `substr(body_text, 1, 280)` in the statement,
as the blog card's is. The statement counts did not move; the rows did, measured
with `pg_column_size` over what the query returns on the 130 000-page mirror:

```
                   whole rows   the fields a card draws
home (9 rows)        37 kB                  1.3 kB
/recent (26 rows)    59 kB                  4.8 kB
```

`Catalog.recent/2` stays for the API's listing and the MCP tool: both answer with
a page and hand it to code that expects one.

### The suite's own fixture, re-measured at 150 000 pages (2026-12-12)

`scripts/profile.sh reader` on a box that was also running another suite, so the
times are an upper bound and the statement counts are the part that holds. The
fixture is the suite's (150 spaces of 1 000 pages — the script now seeds at most
150 000 and refuses more, because a statement count does not move with size and
a bigger fixture only costs seeding time):

| screen | statements | in SQL | median | bytes |
| --- | --- | --- | --- | --- |
| a page view | 3 | 1.33 ms | 2.54 ms | 58.4 KB |
| a space catalog | 11 | 6.11 ms | 11.31 ms | 112.8 KB |
| search, a word every page carries | 13 | 1 721.88 ms | 1 775 ms | 79.5 KB |

The search number is one statement: `ts_rank_cd` over `search_vector` took
**1 709.72 ms** of the 1 721.88. At 40 000 pages the same query answered in
175 ms, so this is the documented shape — the ranking reads every match before
it can sort them — not a regression. It also tripped the suite's own sanity
limit (3 000 ms worst on a loaded box, 4 036 ms measured), which is the check
doing its job: a word in every page of 150 000 is a pathological query, and the
number belongs beside the corpus size, never alone.

### What a sync spends per page (2026-12-11)

The reader screens are measured to the statement; the ingest had never been.
Counted with `QueryCounter` over the demo snapshot — 40 pages, 3 comments, 8
attachments — a run issues **1 386 statements**, which is **34.6 per page**, and
about 320 ms of SQL for those 40 pages. Per page that is: two transactions
(`BEGIN`/`COMMIT` twice), the page's own upsert, its stale/details marks, links,
labels, properties, then the details pass — restrictions read and rewritten,
comments deleted and stored, attachments compared, `details_synced_at` written.
Serially (one page at a time, so the per-page cost is visible) the database is
**47 % of a run's wall time**: 438 ms of SQL inside 928 ms.

Three findings came out of counting it:

* **Labels were three statements per label.** Insert the name (skipping one that
  exists), read back the id it might already have had, write the join row — twice
  for a page with two labels, plus the array, plus its own transaction. They are
  now three statements per *page*: one `insert_all` of the names, one read of
  their ids, one `insert_all` of the join rows. On the 40-page run the labels
  went from **211 statements to 120** and the run from 1 386 to **1 295**
  (34.6 → 32.4 per page). The rewrite also fixed a real bug: `replace_labels/2`
  wrote the denormalised `labels` array through `Changeset.change/2`, so a caller
  holding the page as it was *before* the write had nothing to change — an empty
  list left the old labels in the array. It is a `Repo.update_all/2` set now, and
  `mirror/label_test.exs` holds the three cases (a list, a shared label, an empty
  one).

* **The cancellation check is 88 statements and stays.** A run asks the
  `sync_runs` row about a cancel between every step — twice a page — and every
  ask is a round trip. A run on this node is stopped by exiting its process
  (`Sync.Runs`), so the row read looked like a round trip that cannot change the
  answer; it was removed and two tests went red: `stop_test.exs` and
  `page_failure_test.exs` hold a run on this node to noticing a cancel written
  to the row **mid-page**, which is how a stop from another process or node
  lands. The read is back, with the reason written where the next person will
  look.

* **The upsert asked for the row it had already been given.** The sync looks each
  chunk's pages up in one statement (`existing_pages/1`) to decide what changed,
  and then `upsert_page/2` asked again — a whole page row (two bodies included)
  per changed page, to learn the id it was holding. The row now travels with the
  decision (`page:` on the upsert) and only the three fields the write reads are
  taken from it: its identity, and whether it was trashed, because a page the
  site lists again is revived unless a person trashed it. The run went **1 295 →
  1 256** statements.

* **The details mark was written twice, and one of the writes bought nothing.**
  A page whose version moved is stale by definition, so the sync cleared
  `details_synced_at` with an `UPDATE` of the row it had just inserted — and then
  the details pass set it again after writing the body. The first write is now a
  column of the upsert itself (`details_stale: true`), which is also what the
  design comment in `Sync.run_work/4` already claimed: *the version change and
  the mark are one transaction*. **1 256 → 1 215** statements.

  It has to be `force_change/3`, not `put_change/3`. The sync hands the upsert a
  row carrying three fields, so its `details_synced_at` is nil in memory whether
  or not the stored row has one — a plain `put_change` drops a change that looks
  like no change at all and leaves the old mark on a page whose version just
  moved. `stop_test.exs` is the test that noticed, and it was red until the
  `force_change/3` went in.

* **Pruning a page's files was one `DELETE` a file.** A page that lost four
  attachments cost four round trips after the read that had just named them.
  The stale rows are read once — `id`, `confluence_id`, `filename`, `blob_key`,
  `page_id`, which is what the log line and the blob delete need, not the row —
  and removed in one `delete_all`. Pruning is now one statement whatever the page
  lost.

* **A page whose labels did not change was relabelled anyway.** A body edit moves
  the version and leaves the labels alone, which is what an incremental run is
  mostly made of, and the label write is five statements: delete the join rows,
  read the label ids, insert them back, set the array (and the `labels` insert
  for a name the mirror does not have yet). The sync now compares the site's list
  with the one the row already carries — the chunk lookup reads that column — and
  writes nothing when they agree. The join rows and the array are written
  together by the last sync of the page, and nothing else in the mirror writes
  either, so equal names mean equal rows. On a run where 39 of 40 pages changed
  upstream and none of them changed labels: **1 024 → 829** statements, five per
  changed page. `sync_test.exs` holds both sides ("a page whose labels the site
  changed is relabelled", "a re-read page whose labels did not change writes no
  label rows").

* **A page the mirror had never held was asked to clear what it cannot have.**
  Every page's first write opened with four statements that remove what is no
  longer listed — the label joins, the properties, the comments, and the read a
  file prune starts with — and a page inserted by this run has none of them: its
  own rows are the ones this write creates, and both tables cascade with the page.
  The sync passes `fresh`/`new_page?` down for the pages it creates (a page that
  comes back from the trash is an update, so it is not "fresh"), and the property
  rows are one `insert_all` instead of one insert per key. On the initial
  snapshot: **1 215 → 1 053** statements.

What is left is structural: two transactions per page (the page row and its
details, which must be able to fail apart), the details pass reading and
rewriting a page's restrictions and files one page at a time, and a comment
written as a row and then a body.

* **Every page was asked whether it had anything to clear.** Properties,
  comments and files are each written as a whole set, so each writer opens by
  clearing what is there — a `DELETE` apiece, plus a read for the file prune, on
  pages that by and large hold none of the three. One statement per chunk of
  pages now answers it for all of them (`Mirror.detail_presence/1`: three
  `EXISTS` probes per page, from each child table's `page_id` index), and a writer
  skips its clearing when the answer is "nothing there".
  The read is a shortcut, never an assumption: a caller that did not look passes
  nothing, and then every writer clears as it always did. That is also what keeps
  the other direction true — a page that *does* hold properties still loses the
  ones the site dropped (`sync_test.exs`, "a page whose property macro the site
  dropped"). Incremental run: **827 → 712** statements, and an initial snapshot
  is unchanged at 1 055 (nothing exists to probe).

* **Every page asked who was watching it.** Notifying a changed page read its
  subscribers — the page's own and its space's — one statement a page, forty a
  run, to find out that nobody was watching. `Notifications.subscriptions_for_pages/1`
  asks the batch's pages and spaces in one statement, and `page_changed/3` takes
  that answer as `subscriptions:`; `nil` still means "read it here", which is what
  a caller outside the sync does. Nothing is read at all when notifications are
  switched off. `sync_test.exs` holds the case that matters, a page watched
  through its space *and* through itself coming out of the one read. Initial
  snapshot: **1 013 → 974**; incremental run: **668 → 639**.

The rounds together, for the same 40 demo pages:

| run | statements before | after | per page |
| --- | --- | --- | --- |
| an initial snapshot | 1 386 | 974 | 34.6 → 24.4 |
| an incremental run, 39 pages changed, no label changes | 1 024 | 639 | 26.2 → 16.4 |

with a label-clearing bug fixed on the way.

### The page index was rebuilt for every page (2026-12-11)

`Mirror.replace_links/2` resolves a rendered link's target through
`page_index/0` — a map of **every live page**, keyed by the site's id. It asked
for that map itself, once for every page whose links were rewritten, so a 40-page
run read it 41 times: once per phase and once per page.

On the developer mirror that read is not a cheap one:

```
130 057 rows, 10 206 buffers, 1 361 ms    (one page_index on the 173 MB mirror)
```

so a run's link work was quadratic in rows read — invisible at 40 pages, and at
40 000 pages it is forty thousand rebuilds of a map of forty thousand rows. It is
the clear example of the rule this document keeps meeting: statements are the
lever, but a statement whose *plan* reads the whole table is not a small
statement, and putting one inside a per-page loop is not a statement at all.

The details pass already builds the map once per batch — every entry's render
context carries it, because that is what resolves titles and URLs. `replace_links/3`
takes it as `index:`, and asking `page_index/0` itself is now only the fallback
for a caller that has none. The demo run: **712 → 673** statements, and the index
is read **once** instead of 41 times.

### A mention asked the directory who somebody is (2026-12-11)

The same shape, one indirection further in. Rendering a body resolves every
mention through the render context's `person_lookup`, which was
`Mirror.find_author/1` — and that asked `authors/1`, a grouped pass over **every
page** in the mirror, then searched the result for one account id. The answer it
was looking for is a yes/no ("does this account have a page here?"), and a body
naming forty people asked the directory forty times.

Measured on the developer mirror (130 057 pages):

```
the directory's grouped pass       63.6 ms   (one `authors/1`)
this account's own byline       0.07-42 ms   (one indexed probe; 42 ms for the
                                              author of 43 351 pages, whose count
                                              is the whole index range)
```

Two changes, one per question:

* the render context asks `Mirror.person_page?/1` — two existence probes, from
  `pages_author_recent_index` and `group_members` — because a mention needs to
  know whether the page exists, not what the person wrote. `Renderer`'s person
  check is a truthiness test now, so either answer works;
* `find_author/1` itself asks for that account's byline (grouped over its own
  rows, ordered by name so two spellings resolve as the directory resolves them)
  instead of reading the directory. The people screen and the "authored by"
  macro still get the name, account id, page count and last change; they just no
  longer cost a scan of the whole table to get them.

Neither change moves the statement count much on the demo — two mentions, forty
pages — which is exactly why it is written down here with a cost per call instead:
the count was never the problem.

### A titled link read the page it pointed at (2026-12-12)

The last lookup in that context that answered with more than the question asked.
A body's `/display/KEY/Title` links were resolved through
`Mirror.find_page_by_title/2`, which answers with the page — **both bodies** — and
preloads its space, because a caller may want to render it. A link only needs a
URL, and one page can carry a dozen of them.

`Mirror.page_ref_by_title/2` asks for the three columns a URL is built from, in
one statement and one row, and the renderer takes either shape from a lookup. The
demo's incremental run: **9 statements fewer** (the space preload), and two bodies
per titled link no longer read. An initial import sees no change at all, and that
is the tell: a title the mirror does not hold yet answers with no row, so there was
never a preload to save.

### A page's render, on a body big enough to matter (2026-12-12)

The statement count was never the whole cost. Rendering a real 11 kB body from the
developer mirror takes **2.7 ms**; the same body repeated to 232 kB (a large
Confluence page) took **88 ms**, against roughly 4 ms of SQL a page. Measured on
that body (`Renderer.render/2`, median of eleven runs):

```
as it was                                    88.2 ms
one walk to drop element names               74.6 ms
the text taken from the tree it drew         53.2 ms
```

Two things were paying for nothing:

* **One tree walk per element name.** `remove_unsafe_elements/1` and
  `drop_text_excluded/1` each ran `Floki.filter_out/2` once per name — six walks
  to drop `script applet form input button`, seven more to drop the chrome from
  the text — and each walk visits every node of the body. Both are one walk
  against a `MapSet` now (`drop_elements/2`).
* **The page's text was produced by parsing its own HTML again.** `render/2`
  serialised the tree, then `plain_text/1` parsed the result to get `body_text`.
  The text now comes from the tree that was just drawn (`plain_text_of_nodes/1`,
  the same steps as `plain_text/1` applied to nodes). `body_text` is what the
  search index and every snippet are made of, so `renderer_test.exs` asserts, for
  every page of the demo snapshot, that the text a render reports equals
  `plain_text/1` of the HTML it produced.

It is linear in body size, which is what makes it matter at scale: at 0.14 ms per
kB rather than 0.23, a 20 kB page is 2.8 ms of CPU instead of 4.6, and 130 000 of
them is six minutes rather than ten — and CPU, unlike a scan, parallelises.

Two more ideas were measured on the same 232 kB body and **not kept**:

* collecting the page's links in the same walk that rewrites it (instead of
  `Floki.find("a[href]")` and then the rewrite) — five medians of eleven runs each
  put the fused version at 53.1 ms against 53.4 ms, which is the noise of this
  machine, for a custom tree walk in place of Floki's; it was reverted;
* carrying the inter-tag whitespace through the parse inside its own markers
  rather than base64-ing each run — unmeasurable on that body because a real
  Confluence export contains **no** inter-tag whitespace runs at all (0 in 11 887
  bytes of a real page). The encoding stays, since nothing showed it costs
  anything.

Which is the local lesson: a profile of the *parser* was worth trusting, and these
two were guesses about it that the clock did not confirm.

### A comment is looked up once, not once per comment (2026-12-11)

A comment is a row before it is a body — its files point at the row, and the
body is rendered once they are known — so the writer looked the row up by the
site's id first. That was one `SELECT` per comment, and another per reply to find
the comment it answers. A page with a 60-comment thread cost **264 statements**
to re-read, **120 of them reading comments**.

Both questions are now answered from one read of the page's comments (its
`page_id` and the ids the site listed), with the by-id lookup kept as a fallback
for a comment this page did not list last time. That fallback is not decoration:
a comment's id is the site's, so a comment the mirror already holds under another
page is *moved* rather than written twice under a new row —
`child_changes_test.exs` holds it. The same page now costs **147 statements**,
**2 of them reading comments**, and the read is one per page with a thread, not
per comment.

### The directory prices the page, not the mirror (2026-12-11)

Every card in the space directory says what its space holds, and that was
answered by one `GROUP BY` over `pages`: the whole catalogue read to draw a
screenful of cards. On the 130 000-page mirror, warm, in the database:

```
group-by over every page        48-68 ms   (780 ms on the first, cold run)
counted per listed space        ~5 ms      (264 ms cold)
```

The second shape is `Catalog.spaces/2` now: the page of spaces is chosen first —
restricted, filtered, ordered, cut to a page — and one statement counts the
spaces that page holds (`WHERE space_id IN (…) GROUP BY space_id`, an index scan
per space on `pages_live_by_space_index`). It is **one statement more** and two
orders of magnitude cheaper, and its cost follows the page rather than the site.

The trade is the one this document keeps making: statements are the lever on a
remote database, but a statement whose *plan* reads every row is not a small
statement. A count that grows with the content is still the smell it was; what
changed is that the count is now asked of the rows on screen.

A space with nothing live in it is still a card with zeros — the counts are
joined onto the spaces, not the other way round — and a trashed page is still
not counted. `catalog_test.exs` holds both, and the scale harness now draws the
directory too (7 statements, 6 ms on a 300-space fixture).

### Where the wall is

Latency at a fixed concurrency says nothing about capacity. The `throughput`
profile asks for a fixed arrival rate and reports what the mirror answers with;
raise `RPS` until p95 breaks and the p50 climbs with it — that is the knee, and
it is queueing, not a slow query.

```bash
scripts/capacity.sh --rates "200 350 400 500"
# the same thing on a server that is already up:
k6 run -e PROFILE=throughput -e RPS=300 -e DURATION=60s \
  -e BASE_URL=http://localhost:4000 k6-load-tests/reader.js
```

Measured on 2026-12-12 on an 8-core laptop whose load average was already
between 12 and 14 — so k6, the mirror and the Docker Postgres shared fewer cores
than there are — against the same mirrored site (130 057 pages, `POOL_SIZE=20`,
scheduled sync off, reader rate limit raised out of the way). Offered rate is
what k6 asked for, served is what came back; a dropped iteration is k6 giving up
on an arrival slot because no worker was free, which is the clearest sign the
mirror is the limit and not the test.

| asked | served | median | p95 | p99 | dropped | rig |
| --- | --- | --- | --- | --- | --- | --- |
| 100 | 99 | 88 ms | 170 ms | 295 ms | 0 | dev server |
| 150 | 148 | 177 ms | 602 ms | 856 ms | 0 | dev server |
| 200 | 196 | 600 ms | 1.02 s | 1.32 s | 70 | dev server |
| 300 | **141** | 2.63 s | 13.6 s | 16.9 s | 4 225 | dev server |
| 200 | 200 | 4.7 ms | 16 ms | 97 ms | 0 | release |
| 350 | 348 | 5.7 ms | 349 ms | 676 ms | 0 | release |
| 400 | 396 | 7.6 ms | 1.09 s | 1.45 s | 184 | release |
| 500 | 490 | 11.4 ms | 1.35 s | 1.89 s | 481 | release |

Three things to read off it.

**The dev server's ceiling is a limit of the dev server.** It saturates a little
under 200 rps served, and at 300 rps asked it serves *less* than it did at 200 —
the signature of an offered rate past capacity, where the queue grows until
arrivals are dropped rather than answered. The same build as a release answers
200 rps with a 16 ms p95: twice the rate and sixty times the tail, which is the
`debug_heex_annotations` + reloader + request-line tax measured below (the same
page is 58 653 bytes from the release and 118 893 from the dev server). No
dev-server number here is a capacity number.

**On the release the knee is between 350 and 400 rps.** The median stays in
single-digit milliseconds all the way to 500 — the requests themselves are not
slowing down. What breaks is the tail: at 400 rps one request in twenty waits
past a second while the median is 7.6 ms, which is queueing for something shared,
not a query plan that changed.

**Search is not the wall.** `hey -n 1500 -c 20` against `/search?q=rate` on the
release: 458 rps, p95 100 ms, 1500 of 1500 answers `200`. The mixed `throughput`
profile does not search at all, so this is the screen that would have been
invisible: it is faster per request than the navigation mix, and the full text
read behind it stays where the earlier sections put it.

The earlier record in this document — 200 rps asked, 242 served, p95 418 ms on a
dev server — was measured on a quieter machine, and its "242 served" for "200
asked" is not a bonus: that version of the script built each page URL from the
id, the mirror answered `302`, and every such iteration cost two requests. The
script discovers `_links.webui` now, so served tracks asked. Both dev figures are
true of their day; neither is a capacity, which is why the rig column is above
the numbers and not in a footnote.

### The per-statement floor, measured (2026-12-10)

A reader's page view did 28 statements and took 15-19 ms; a space landing, 23 ms
and 194 rps at `-c50`. Counting the statements was enough to find out why: on
this development box every statement costs 0.3-0.6 ms, whatever it asks.

```
Repo.query!("SELECT 1")                        0.464 ms
Repo.query!("SELECT max(id) FROM pages")       0.598 ms
Repo.one(max(p.id)) (prepared, cached)         0.286 ms
```

That is a round trip across the Docker Desktop boundary —
`confluence_phx_mirror-postgres-1` publishes 5432 from a Linux VM — so no pool
setting or query plan reaches it. **The only lever is the number of statements a
screen spends**, and the same statement is microseconds on SQLite (81 µs
measured), which is why the desktop build is not slow for the same reason.

Two things spent more statements than the screen needed:

* **The permission question was asked of the row.** `can_read_page?/2` loaded the
  page's space, that space's permissions and the page's restrictions — four
  statements — and repeated the answer for the controller and for both readers
  badges. It now asks the rule the listings narrow with (`restrict_pages/2`) by
  the page's Confluence id: **one statement**, one implementation of the rule.
* **The reader's groups were read per statement built.** `restrict_pages/2`
  consults them inside every query it narrows, and it read them from the
  database each time: 20 statements of `group_members` per reader request. They
  are resolved once, when the `Scope` is built, and an administrator's scope
  carries none because nothing asks.

Measured before and after, in-process and through `hey -n 10000 -c 50`:

| | statements | in-process | `hey` |
| --- | --- | --- | --- |
| page view | 28 → 18 | 18.2 → 9.2 ms | 284 → 358 rps (p50 169 → 112 ms) |
| space landing | — | 23.0 → 15.7 ms | unchanged within run-to-run noise |

The budgets in `test/confluence_phx_mirror_web/query_budget_test.exs` are pinned
to the new counts, including a reader's page view, which is the screen the rule
is consulted on.

### A dev server is not a capacity number

The same page, the same `hey -n` and the same database, measured on both:

| | requests/sec | p50 | bytes on the wire |
| --- | --- | --- | --- |
| `mix phx.server` (dev) | 109 | 384 ms | 93,177 |
| the release (`MIX_ENV=prod`) | 346 | 128 ms | 45,923 |

The release in that table is the one to measure capacity with, and
`scripts/capacity.sh` is what builds it, starts it and runs the rate curve; it
picks the database from the configured site, so

```bash
CM_CONFLUENCE_SITE=https://<site> scripts/capacity.sh --rates "200 350 400 500"
```

measures that mirror. What the script sets, for the record, and why:

| it sets | because otherwise |
| --- | --- |
| `LOG_LEVEL=warning` | a request line per request is a measurable cost |
| `CM_SYNC_INTERVAL_SECONDS=0`, `CM_READER_RATE_LIMIT_PER_MINUTE` raised | you measure the sync and the limiter, not the mirror |
| `CM_CONFLUENCE_SITE` | a host that resolves to no mirrored site answers `404`, so the release serves an empty shell |
| `MIRROR_AUTO_ADMIN=1` + `MIRROR_ALLOW_UNSAFE_IDENTITY=1` | k6 discovers content through `/wiki/rest/api/*`, which a release refuses anonymously (`401`). This is a local rig on a local database, not a deployment |
| `ulimit -n 65536`, `POOL_SIZE`, a free port, a wait for `/health` | a pool that cannot open, or a first run against a cold server |
| `kill -TERM` on the listener | `bin/<app> stop` wants the release's own cookie and answers `:noconnection` |

The reader those numbers were taken with is the auto-admin one, which is also
the reader the dev-server rows above were taken with, which is what makes the
two comparable. A deployment's anonymous reader does more work (the permission
rule is consulted rather than answered by an administrator's scope), so a
deployment's capacity is at or below this figure, never above it.

Three dev-only things account for it: `debug_heex_annotations` puts a comment
per rendered component into the markup (`config/dev.exs` — twice the bytes, and
the rendering behind them), the code reloader `stat`s every static path on the
way to the router, and every request writes a log line. The first is
compile-time and cannot be switched off at boot; the third is `CM_LOG_REQUESTS`
(a release writes no request lines unless it is set — see
[request lines](operations.md#request-lines)), and `LOG_LEVEL=warning` silences
them on a dev server too.

There is a fourth that does not look like a plug in the stack trace, and on a
screen with nothing to render it is the largest of them. `endpoint.ex` adds
`Phoenix.Ecto.CheckRepoStatus` when `code_reloading?` is true, and that plug
**creates the migrations table and reads the applied versions on every
request** — `CREATE TABLE IF NOT EXISTS schema_migrations`, then `SELECT version
FROM schema_migrations`. Against the Docker Postgres it measured 4.6–6.3 ms per
request on a quiet box, and it is two of the four statements `/health` runs on a
dev server; the same endpoint answers `/health` in 30–47 ms where the release
answers in 1 ms. The statements themselves cost the same in both (0.3–0.6 ms),
so a dev server can show a shape but cannot rank two versions fairly. Capacity
belongs to the release either way.

What is left on that screen is five LiveView islands (the rail's presence, its
count, the Watch button, the space switcher, the header search), each resolving
its reader in its own process: that is a scope per island, and the next step
there is caching the reader's resolution rather than the statements.

### A page view reads its bundle once
The nine questions a page view asked about the same page — ancestors, children
and their count, files, comments, links in and out, the sidebar branch — are one
bundle now (`Mirror.page_view_bundle/2`), kept until the content moves the way
the totals are, and filed under `Authorization.viewer_key/1`: the reader's
identities and groups, which is what the permission rule asks about, so a bundle
narrowed for one reader is never handed to another. A changed permission row
moves the version the bundle is kept against, and a reader who joins a group is
answered afresh because their key changed.

Statements per page view, warm (the first request after a change still reads):

| | before | after |
| --- | --- | --- |
| a stranger | 19 | 7 |
| an administrator | 22 | 13 |
| a signed-in reader on a site with permissions | 38 | 28 |

Three more round trips went with the same reasoning: the content version is now
read **once per request** (`Plugs.ContentVersion`, dropped before the response
leaves) instead of once per `Counters.fetch`; the footer's last successful run
is kept against that same version, which now counts the newest `sync_runs` row,
so a finished run is the one it names; and the space switcher uses the window the
request already resolved instead of reading it again.

Throughput followed the statements: this page answered 854 rps at c50 before the
folding and **1,012 rps at c25** after it, with 3.2 ms of CPU per request (3.15
of 8 cores) and `/health` at 3,900 rps — so the HTTP layer and the renderer are
not the wall.

### The resolution is remembered too (2026-12-11)

The cache that answers "store it in ETS and stop paying the round trip" was
already here: `Mirror.Counters` is a public ETS table, keyed by a *content
version* (`max(pages.id)`, `max(pages.updated_at)`, the live space count, the
newest permission row of each table, the newest sync run) rather than by a timer,
bounded at 10 000 entries, and read once per request (`Plugs.ContentVersion`).
The page's bundle has been under it since the folding above.

What was still paid on every page view was the resolution: turning a URL into a
page through the permission rule. It is now `Authorization.find_page/3`, filed
under `{space key, id, viewer_key}` — the same rule run inside the statement, the
same viewer key the bundle uses, the same version, so a page outside a reader's
reach is remembered as *not found* for that reader and looked up afresh for one
who may see it. Measured at 40 000 pages: a page view goes **4 statements to 3**
and 2.5 ms to about 1.9; a root page and a deep page likewise.

The one statement left is the version probe, and it is shared by everything the
request asks. Taking it to zero means the version moving by *push* — writers
bumping an epoch over `Phoenix.PubSub` — and that trades a per-request answer
that is current by construction for one a dropped message could leave stale.
That trade is not made here; if it ever is, this is the paragraph that says what
it costs.

Read the "ETS takes a page from 18 statements to 0 and the ceiling 10–50×"
advice against these numbers: it was written when a page view was 28–38
statements. It is now 3, so the same cache buys about a third of the milliseconds
it once did, and the screen where a cache would still matter is search (14
statements, 175 ms at 40 000 matches) — which is a question about ranking
matches, not about remembering them.

### What the release answers now (2026-12-11)

The round that took presence off the request path, kept the skin registry, let
the Watch island use the request's own rows and decided administration from the
groups the request already read was measured on SQLite first (a page view
2.176 → 1.546 ms in-process). The server edition is where statements cost, so
the same screens were measured again against the Docker Postgres, `MIX_ENV=prod`,
over the demo space:

| screen | first request in the VM | steady | in-process, steady | `hey -n 800 -c 25` |
| --- | --- | --- | --- | --- |
| page view, 48 KB | 13 | **2** | 2.6–2.9 ms | 0.8–1.8k rps |
| page view, 34 KB | 10 | **2** | 1.9–2.5 ms | 1.8k rps |
| space landing, 57 KB | 14 | **4** | 2.3–2.8 ms | 0.7–1.0k rps |
| `/health` | 3 | **2** | 0.6–1.0 ms | 2.9–4.9k rps |

A stranger's page view is two statements: the content version, and the page.
The readable-pages rule rides inside that second statement — `find_page_by_path/3`
narrows by it, and a page outside the reader's reach is then not found rather
than found and refused, which is the same 404 an unmirrored page gets. Measured
as a pair on this box, the folded lookup took 0.80 ms against 0.98 for the two
statements it replaced. The landing's four add the space and its permissions.
The first request in a VM is the expensive one because it fills the bundle, the
counters and the version with it.

The rps column is `hey` with `CM_READER_RATE_LIMIT_PER_MINUTE` raised, and every
run in it answered **800 × 200**: a page view under the default limit (240 HTML
requests a minute) answers 429 to almost all of 800, and `hey` then reports a
number that is the limiter's speed, not the mirror's. Read the status
distribution before the requests/sec. Even so the figure moves with the machine
— the long page measured 821 and then 1,803 rps minutes apart on a box at load
9–11 — so the statement column is the one to keep. What it says is that a page
view asks the database about its own page and nothing else; the chrome around it
is the shell's, and the shell's answers are kept against the content version.

### The gauges ask one question, not three

The catalogue gauges are polled every ten seconds on a server
(`catalogue_metrics`, set in `config/prod.exs`), and each poll used to read
`Resources.database/0` — which weighs the whole default tablespace (a directory
walk, 12 ms on a 179 MB mirror) and every user table (21 ms) to fill a struct —
for the one number a chart reads. In-process against the Docker Postgres that
was 6.4 ms on the demo catalogue and 27 ms on the 179 MB mirror; the new
`Resources.database_bytes/0` asks `pg_database_size` alone (0.7 ms and 4.4 ms)
and answers the same number, which `metrics_test.exs` holds the two to. The
dashboard still asks the expensive question: it prints the breakdown.

### The pool is not a knob to turn up

With seven statements per page and 15 connections, the database delivers about
7,000 statements/s. More connections do not add to that:

| `POOL_SIZE` | c25 | c50 | c100 |
| --- | --- | --- | --- |
| 8 | 695 | 1,004 | 975 |
| 15 | **1,012** | 966 | 975 |
| 30 | 897 | 833 | 933 |

Eight starves the room, fifteen is the plateau, thirty is contention. The
ceiling is the aggregate round-trip throughput of a Postgres behind a VM, which
is why the only lever left is the number of questions.

What is left is the shell: the page's own lookup, the permission question asked
by the page and by each of the two presence badges, and the switcher's list.
Those are the next round trips to fold, and after them the render itself, not the
database, is what a page costs.

Nothing live is in the bundle. Presence, the Watch button and a page's live
embeds keep their own processes and are rendered into every answer, so a page
served from the kept bundle still shows who is reading it and follows them as
they arrive (`reader_page_presence_test.exs` holds that to a test). The table is
bounded: at 10,000 entries it is dropped whole rather than grown, because every
entry can be read again.

### SQLite: a pool of one is a queue

The desktop build reads a catalogue file, and it ran with `pool_size: 1` on the
theory that SQLite has one writer. It does — but under WAL a reader does not wait
for the ingest, and with one connection every reader waited for every other one:

```
16 concurrent statement streams, cheapest query there is
pool_size=1: 12,303 statements/s
pool_size=2: 23,088
pool_size=4: 35,925
pool_size=8: 37,895
```

Four is where the curve flattens, and it is what `config/desktop.exs` sets.

### The islands were reading the reader again

Every page in the shell carries three LiveViews — the space switcher, the header
search box, the presence count — and a page view adds two more (the readers
badge, the Watch button). A LiveView rendered into a controller page is mounted
inside the request, and a mount that resolves its own reader or its own space
list asks the database for something the request already has.

They were. `Map.get(socket.assigns, :current_scope)` looks like it reads what the
conn handed over, and it never did: a static render puts the conn's assigns in
`socket.private.assign_new`, and `assign_new/3` is the only thing that reads
them. So every island fell through to its own lookup.

Measured on the desktop build (SQLite, warm cache, one page view, Ecto's own
telemetry):

```
before  13 statements   6 × users, 3 × spaces, 2 × pages, 1 × subscriptions, 1 probe
after    7 statements   1 × users, 2 × spaces, 2 × pages, 1 × subscriptions, 1 probe
```

Each island now asks for the request's copy through `assign_new/3`, and the
space switcher has an assign of its own (`:switcher_spaces`), because `:spaces`
is the sidebar's list and screens replace it with their own catalog. The
page-view budgets in `query_budget_test.exs` came down with it: a reader's page
view 28 → 14 statements, an administrator's 13 → 7, the home page 12 → 9.

In-process, serial, on this machine (`mix run` and the endpoint's own pipeline,
fifty requests after warm-up):

```
                          before    after
a page, 61 KB body        4.99 ms   2.49 ms
a page, 14-byte body      4.90 ms   2.08 ms
a space landing           5.94 ms   2.30 ms
/health                   0.18 ms   0.10 ms
```

Through a socket, `hey -c 25` against the same SQLite catalogue:

```
                          before    after
/spaces/DS                  247 rps   314 rps
a page, 61 KB body          318 rps   582 rps
a page, 14-byte body        280 rps   473 rps
```

Two things that follow from this. A page view's cost is **fixed**, not body
proportional: a 61 KB body and a 14-byte body cost the same 4.9 ms, so what a
reader waits for is the shell around the body, not the body. And the body size is
therefore not a lever: the emoji pass was — `Emoticons.html/1` scanned every body
three times whether it carried an emoticon or not (1.85 ms of the 4.9), and it
now looks for the markup with one literal search per needle and skips the passes
when there is nothing to replace (0.41 ms).

### Presence belongs to the socket

The readers badge is rendered twice into every page view — the rail's widget, and
the count where the rail is hidden — and each mount asked the permission rule
whether the reader may read the page. For a page the request had already opened,
answered and handed to the island: two statements a signed-in reader paid on
every page view, for an answer already on the path.

A static render is the request's own path, so it now asks nothing about presence.
It draws the widget with a dash where the number goes, and the socket fills it
when it connects — a connected mount is off the request, and by then the page has
been answered.

```
a stranger's page view   7 statements    7 statements (the rule answers a public page without one)
a reader's page view    14 statements   12 statements
```

The distinction is worth keeping in the code: presence may arrive *after* the
page (a count of who is here is about the moment, not the content), which is why
it is allowed to load post-mount while the page's own data is not.

A first value pushed with `send_after/3` from the static render is the same work
placed later, so it buys nothing: the mount that runs on connect is already off
the request, and doing the work there means the first patch the socket sends
carries the real number instead of a dash followed by a number.

### The rest of what the request already had

The same question, asked of the rest of the shell, found three more:

* **The theme.** One request asks for the skin registry three times over — the
  theme's name for `<html>`, the attributes it wears, and the `<style>` it emits
  — and each call validated every declared colour and wrote the pack's rules out
  as a string again. The registry is now built once per *set of declarations* and
  kept in `persistent_term`, keyed by the declarations themselves, so a pack a
  deployment stops declaring leaves the stylesheet on the same call that would
  have used the stale one. The theme plug went from 0.158 ms to 0.001 ms.
* **The Watch island.** It is rendered into the page and looked the page and its
  space up again — two statements for rows the request had loaded, checked and
  handed over in its assigns. It now takes those through `assign_new/3`; the
  connected mount, which has no request behind it, still reads and re-checks.
  Whether the reader already watches them is a row about the reader, not about
  the page, so the answer carries the control disabled and the socket fills it
  in — the third statement, and the last one that was not about the content.
* **The shell's space window.** A screen that shows a space draws that space's
  tree in the sidebar; the only other reader of the list is the top bar's
  switcher, and a menu's contents are asked for when it opens. Those screens
  therefore hand the list to the switcher's own socket, which reads it on
  connect (`assign_new` finds the conn's copy on the screens that do build one).
  The sidebar of a screen with no space still gets the window in the request.
* **The reader's groups.** Whether a reader administers the mirror is decided
  when the scope is built, and one of its three sources is a Confluence group —
  a query. The scope then reads the reader's groups anyway, because every
  permission question narrows by them, so the same list now answers both. The
  account's own two sources (the role, a seeded address) are checked first and
  still cost nothing; an administrator's groups are never read.

```
                                before    after
in process, a page, 61 KB body  2.176 ms  1.546 ms
a page, 14-byte body            1.962 ms  0.990 ms
a space landing                 2.300 ms  1.603 ms
/health                         0.100 ms  0.084 ms
statements, a page view (admin)  7         3
statements, a page view (reader) 12        5
```

Five statements for a reader, three for the desktop's own administrator (whose
page view asks no permission rule), and every one of them is the answer: the
content version the caches are keyed by, the reader, the groups that narrow what
they may see, the page itself, and the permission rule for it. What is left of
the shell — who is here, what the reader already watches, the spaces the menu
would offer — arrives on the sockets that follow the page.

What is left of a page view is the browser pipeline (**0.13 ms** — it was 0.46 ms
before the space window stopped being read on a space screen and 1.19 ms before
the theme registry was kept), the shell and its six islands (~0.5), the template
(~0.35 for a small page), and those five statements. The islands are now the
largest single item, and they are the architecture: each one is a LiveView the
page renders into itself, which is what lets presence and the Watch control
answer on their own socket.

Through the socket, `hey -n 800 -c 25` against two servers on one idle machine,
alternating rounds — the build from before these changes and the one after:

```
                          before     after
page, 61 KB body          907 rps   1250 rps
```

And on the finished build alone, three rounds each: a 14-byte page 1547-1946 rps,
the space landing 541-576 rps. The short page and the space landing moved the
same way in the comparison, but two servers sharing one machine disagreed
between rounds by more than the difference, so only the run that separated
cleanly is quoted there. Statement counts and in-process times are the numbers to
trust for the small changes; throughput is for the sum of them.

## Things that look like performance problems and are not

* **The first request after a sync** on the home page used to be seconds at a
  million pages, because the totals were counted per request. They are cached
  per content version now (`Mirror.Counters`), and a sync recomputes them when it
  finishes.
* **A `:manual` sandbox and a million rows.** Seeding the suite's fixture takes
  minutes inside one transaction; the sandbox's default ownership timeout is two
  minutes, which is why the scale suite asks for a longer one. If you see
  `owner … timed out`, that is the fixture, not the mirror.
* **A cache that outlives a rolled-back transaction.** ETS is not transactional,
  so the suite calls `Mirror.forget_totals/0` before every test. A script that
  writes rows directly should call it too.
* **Search that finds everything.** Generated content shares a vocabulary, so a
  query for a common word matches most pages and looks slow; that is the ranking
  cost of a large result set, and a query for a page-specific phrase is the fair
  comparison. The cost is proportional to the text the ranking has to read, not
  to the page of results: on the synthetic fixture (30 000 pages with long
  bodies) a query matching every page is **202–229 ms**, and on the 130 000-page
  mirror a term matching 98 % of it was **126 ms** — both almost entirely
  `ts_rank_cd` over the matching vectors.
* **The stored title vector that looked obvious and was 2× worse.** The title
  tier of the ranking built `setweight(to_tsvector(…, title), 'A')` per matching
  row, which is work per row, so storing it as a generated column looked like a
  free win. Measured on the same fixture, interleaved, same results: the stored
  column took **229 ms** where the expression from the title string took
  **126 ms**. A stored `tsvector` is bigger than the title it came from (it
  carries lexeme positions), so a ranking pass that reads every row now detoasts
  and parses more bytes than it saved in CPU. It is not there; the migration was
  written, measured, and rolled back.
* **A plan chosen from statistics that predate the fixture.** The scale fixture is
  seeded inside a sandbox transaction, so `pages` statistics describe the
  database *before* it; the same search measured 130, 340, 229 and 259 ms across
  four identical runs on the same 30 000-page fixture. The harness now runs
  `ANALYZE` after seeding, which is what makes a number comparable to another
  one — and even then, read a search number beside the statement it came from.
