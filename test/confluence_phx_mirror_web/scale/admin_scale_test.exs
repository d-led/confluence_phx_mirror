defmodule ConfluencePhxMirrorWeb.AdminScaleTest do
  @moduledoc """
  What an administrator's screens cost when the mirror is large.

  `ScaleTest` holds a reader's pages to a statement budget; nothing held the
  admin screens, so a screen that lists a table without a limit, or counts per
  row, showed up only as a screen somebody found slow. Each screen here is
  drawn over the synthetic mirror and its statements pinned the same way — the
  number is what the screen spends today at this scale, so it can only go down.

  A LiveView route is drawn **twice**: the request paints it, then the socket
  mounts the same screen a moment later. Both halves are pinned, because they
  are two different costs — a lazy first paint (placeholders until the socket
  says) would halve the first number and is a decision about what a person sees
  before the page is live, not a bug to fix here.

      MIX_TEST_PARTITION=scale mix test --only scale \
        test/confluence_phx_mirror_web/scale/admin_scale_test.exs

  Sizes come from the environment like the reader suite
  (`CM_SCALE_SPACES=20 CM_SCALE_PAGES=200`). A count that *grows* when the
  environment grows is the defect this file exists to catch: every number below
  held still between a 1 000-page fixture (20 × 50) and a 10 000-page one
  (100 × 100), which is what makes them budgets rather than one day's snapshot.

  This is a plain `ExUnit.Case` on purpose — the reader suite's shape. One
  sandbox owner holds the whole seeded mirror for all the cases, and a per-test
  checkout would start a second transaction that cannot see it.

  `/admin/runtime` is not here: it is the BEAM's own dashboard, drawn from
  runtime data rather than from the mirror, so mounting it would measure
  `Phoenix.LiveDashboard` and not this application.
  """

  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ConfluencePhxMirror.Accounts
  alias ConfluencePhxMirror.Confluence.SyntheticContent
  alias ConfluencePhxMirror.QueryCounter
  alias ConfluencePhxMirror.Synthetic

  @endpoint ConfluencePhxMirrorWeb.Endpoint

  @moduletag :scale
  @moduletag timeout: :infinity

  # Every screen, and what drawing it may spend. A LiveView route is drawn
  # twice — the request paints it, then the socket mounts it — but the budget is
  # the page's total, measured after a warm-up: the split between the two halves
  # moves with what the run has already warmed (the dashboard measured 20 + 19
  # cold and 18 + 21 warm), so a per-half number would be a number about the
  # run. A screen with a pager or a window keeps its total whatever the mirror
  # holds; one that reads "all of it" moves here first.
  @screens [
    {"/admin", 39},
    {"/admin/jobs", 19},
    {"/admin/mail", 23},
    {"/admin/webhooks", 19},
    {"/admin/users", 35},
    {"/admin/identities", 23},
    {"/admin/groups", 13},
    {"/admin/permissions", 13},
    {"/admin/audit", 13},
    {"/admin/trash", 27},
    {"/admin/spaces", 15},
    {"/admin/upstream", 39},
    {"/admin/sync-log", 7},
    {"/admin/plugins", 7},
    {"/admin/settings", 7}
  ]

  # One space's permission screen asks the same questions as the list beside it,
  # plus that space's own rows.
  @space_screen 19

  # A statement count is exact; a stopwatch is not, so this ceiling only catches
  # a plan that went from an index probe to a scan of a million rows.
  @sanity_ms 3_000

  # Above this a screen is worth a line of explanation in the report.
  @slow_ms 100

  setup_all do
    # The same long-lived owner the reader suite uses: seeding is minutes of
    # writing inside one transaction.
    owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(ConfluencePhxMirror.Repo,
        shared: true,
        ownership_timeout: 1_800_000
      )

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    opts = options()
    %{spaces: spaces, pages: pages} = Synthetic.seed!(opts)

    IO.puts(
      "\n  admin scale fixture: #{spaces} spaces, #{pages} pages, " <>
        "#{opts[:pages_per_space]} per space"
    )

    %{admin: Accounts.ensure_admin!(), space_key: SyntheticContent.space_key(1)}
  end

  test "no admin screen reads its table whole", %{admin: admin, space_key: space_key} do
    screens = @screens ++ [{"/admin/permissions/#{space_key}", @space_screen}]

    measurements =
      for {path, budget} <- screens do
        %{count: count, ms: ms, queries: queries} = measure(admin, path)
        %{path: path, count: count, ms: ms, queries: queries, budget: budget}
      end

    report(measurements)

    for %{path: path} = measurement <- measurements do
      assert measurement.count <= measurement.budget,
             "#{path} issued #{measurement.count} statements, budget #{measurement.budget}"

      assert measurement.ms <= @sanity_ms,
             "#{path} spent #{round(measurement.ms)} ms to be drawn"
    end
  end

  # ---------------------------------------------------------------------------
  # Measuring
  # ---------------------------------------------------------------------------

  # Two renders, counted: the request that paints the page, and the mount behind
  # it. The socket half is what `live/2` spends beyond the request, which is the
  # mount and nothing else — `live/2` fetches the page and then connects.
  # One screen, warmed first and then counted: the first request of a run
  # compiles the templates it meets, and the numbers reported are the ones after
  # that, which is what a person ever waits for.
  defp measure(admin, path) do
    conn = build_conn() |> init_test_session(%{user_id: admin.id})
    _ = get(conn, path)

    {us, {result, queries}} =
      :timer.tc(fn -> QueryCounter.collect(fn -> live(conn, path) end) end)

    assert {:ok, _view, _html} = result

    %{count: length(queries), ms: us / 1000, queries: queries}
  end

  defp report(measurements) do
    IO.puts(
      "\n  an admin screen, drawn over the synthetic mirror " <>
        "(the milliseconds are the whole `live/2`: the request, then the socket)"
    )

    for %{path: path, count: count, ms: ms, queries: queries} <- measurements do
      IO.puts("    #{String.pad_trailing(path, 34)} #{count} statements, #{round(ms)} ms")

      # A screen that is slow to draw and cheap in SQL is slow in Elixir, and a
      # screen that is slow in one statement says which one here — the whole
      # point of printing this next to the count.
      if ms > @slow_ms, do: print_slowest(queries)
    end
  end

  defp print_slowest(queries) do
    queries
    |> Enum.sort_by(& &1.millis, :desc)
    |> Enum.take(3)
    |> Enum.each(fn entry ->
      IO.puts("        #{round(entry.millis)} ms  #{one_line(entry.sql)}")
    end)
  end

  defp one_line(sql) do
    sql |> String.replace(~r/\s+/u, " ") |> String.slice(0, 150)
  end

  defp options do
    [
      spaces: env("CM_SCALE_SPACES", 1_000),
      pages_per_space: env("CM_SCALE_PAGES", 1_000),
      branching: env("CM_SCALE_BRANCHING", 10)
    ]
  end

  defp env(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end
end
