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

  # Every screen, and what each of its two renders may spend. A LiveView route
  # is drawn twice — the request's static render, then the socket's connected
  # mount a moment later — so the two are pinned apart: a change to either half
  # has to show up as a change in that half. A screen with a pager or a window
  # keeps its numbers whatever the mirror holds; one that reads "all of it"
  # moves here first.
  @screens [
    {"/admin", {20, 19}},
    {"/admin/jobs", {9, 10}},
    {"/admin/mail", {11, 12}},
    {"/admin/webhooks", {9, 10}},
    {"/admin/users", {17, 18}},
    {"/admin/identities", {11, 12}},
    {"/admin/groups", {6, 7}},
    {"/admin/permissions", {6, 7}},
    {"/admin/audit", {6, 7}},
    {"/admin/trash", {13, 14}},
    {"/admin/spaces", {7, 8}},
    {"/admin/upstream", {19, 20}},
    {"/admin/sync-log", {3, 4}},
    {"/admin/plugins", {3, 4}},
    {"/admin/settings", {3, 4}}
  ]

  # One space's permission screen asks the same questions as the list beside it,
  # plus that space's own rows.
  @space_screen {9, 10}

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
      for {path, {request_budget, socket_budget}} <- screens do
        %{request: request, socket: socket} = measure(admin, path)

        %{
          path: path,
          request: request,
          socket: socket,
          request_budget: request_budget,
          socket_budget: socket_budget
        }
      end

    report(measurements)

    for %{path: path} = measurement <- measurements do
      assert measurement.request <= measurement.request_budget,
             "#{path} issued #{measurement.request} statements to render, budget #{measurement.request_budget}"

      assert measurement.socket <= measurement.socket_budget,
             "#{path} issued #{measurement.socket} statements on the socket, budget #{measurement.socket_budget}"
    end
  end

  # ---------------------------------------------------------------------------
  # Measuring
  # ---------------------------------------------------------------------------

  # Two renders, counted: the request that paints the page, and the mount behind
  # it. The socket half is what `live/2` spends beyond the request, which is the
  # mount and nothing else — `live/2` fetches the page and then connects.
  defp measure(admin, path) do
    conn = build_conn() |> init_test_session(%{user_id: admin.id})

    {_result, request_queries} = QueryCounter.collect(fn -> get(conn, path) end)

    {result, live_queries} = QueryCounter.collect(fn -> live(conn, path) end)
    assert {:ok, _view, _html} = result

    %{request: length(request_queries), socket: length(live_queries) - length(request_queries)}
  end

  defp report(measurements) do
    IO.puts("\n  an admin screen: the request's render, then the socket's mount")

    for %{path: path, request: request, socket: socket} <- measurements do
      IO.puts("    #{String.pad_trailing(path, 34)} #{request} + #{socket} statements")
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
