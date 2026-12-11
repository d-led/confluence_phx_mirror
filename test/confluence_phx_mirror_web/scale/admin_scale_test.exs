defmodule ConfluencePhxMirrorWeb.AdminScaleTest do
  @moduledoc """
  What an administrator's screens cost when the mirror is large.

  `ScaleTest` holds a reader's pages to a statement budget; nothing held the
  admin screens, so a screen that lists a table without a limit, or counts per
  row, showed up only as a screen somebody found slow. Each screen here is
  mounted over the synthetic mirror and its statements pinned the same way —
  the number is what the screen spends today at this scale, so it can only go
  down.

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

  # Every screen, and what drawing it may spend. A screen with a pager or a
  # window keeps its number whatever the mirror holds; one that reads "all of
  # it" moves here first.
  @screens [
    {"/admin", 41},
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
        %{count: count} = measure(admin, path)
        %{path: path, budget: budget, count: count}
      end

    report(measurements)

    for %{path: path, budget: budget, count: count} <- measurements do
      assert count <= budget, "#{path} issued #{count} statements, budget #{budget}"
    end
  end

  # ---------------------------------------------------------------------------
  # Measuring
  # ---------------------------------------------------------------------------

  # One mount, counted: the answer of `live/2` is asserted rather than matched
  # away, so a screen that stops rendering fails here with its own name.
  defp measure(admin, path) do
    conn = build_conn() |> init_test_session(%{user_id: admin.id})

    {result, queries} = QueryCounter.collect(fn -> live(conn, path) end)
    assert {:ok, _view, _html} = result

    %{count: length(queries), queries: queries}
  end

  defp report(measurements) do
    IO.puts("\n  an admin screen, mounted over the synthetic mirror")

    for %{path: path, count: count} <- measurements do
      IO.puts("    #{String.pad_trailing(path, 34)} #{count} statements")
    end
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
