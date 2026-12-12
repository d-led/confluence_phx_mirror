defmodule ConfluencePhxMirrorWeb.Admin.DashboardLive do
  @moduledoc """
  The overview: freshness, sync runs, recent activity and the actions an
  operator needs during a demo or an incident.

  Everything here is a pointer or a summary. The sync log streams the detail,
  `/admin/audit` holds every event, and `/admin/webhooks` holds the deliveries;
  those pages exist so this one stays a glance rather than a dump.
  """

  use ConfluencePhxMirrorWeb, :live_view
  import ConfluencePhxMirrorWeb.UIComponents
  import ConfluencePhxMirrorWeb.AdminComponents

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Confluence.Traffic
  alias ConfluencePhxMirror.Export
  alias ConfluencePhxMirror.Export.{Artifact, Zip}
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Resources
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{ReconcileRun, SnapshotWorker, SpaceWorker, SweepWorker}
  alias ConfluencePhxMirror.Sync.SpaceScope
  alias ConfluencePhxMirror.Sync.SyncRun
  alias ConfluencePhxMirrorWeb.Plugs
  alias ConfluencePhxMirrorWeb.Time

  # Two cadences, because two kinds of number live here. What a run is doing is
  # pushed the moment it happens (`Sync.subscribe_runs/0`), so the strip above
  # the totals moves with the run rather than on a tick; the timer that remains
  # is a heartbeat for the numbers that are not pushed — what the calls cost — and
  # a safety net if a message is ever missed. The totals, the run table, the audit
  # tail and the resource figures move slowly — a mirror's page count does not
  # change between heartbeats — so they are re-read on their own, longer interval,
  # which a deployment can set (`CM_ADMIN_STATS_REFRESH_SECONDS`, 30 by default).
  @progress_ms 15_000
  @stats_seconds 30

  # A press on a download link is answered here within a tick of 250 ms: the
  # request marks itself when it reaches the server, and fifteen seconds of
  # silence is a download that is not coming.
  @download_check_ms 250
  @download_tries 60

  # The "sync one space" panel narrows in the database and takes a window: a
  # site with hundreds of spaces should not feel like a list of hundreds.
  @space_window 20

  # How many finished runs the table lists: enough to see the shape of a day,
  # few enough to read at a glance. The queue above it has its own window.
  @runs_shown 8

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Sync.subscribe_runs()
      :timer.send_interval(@progress_ms, self(), :progress)
      :timer.send_interval(stats_refresh_ms(), self(), :stats)
    end

    {:ok,
     socket
     |> assign(
       page_title: "Overview",
       open_menu: nil,
       space_query: "",
       queued: nil,
       confirm: nil,
       download: %{state: :idle}
     )
     |> assign(spaces_like(""))
     |> load()}
  end

  @impl true
  def handle_info(:stats, socket), do: {:noreply, assign_stats(socket)}

  # The press of a download is answered by the request that serves it, not by
  # the browser: 250 ms apart, until the archive request has arrived. A press
  # that produced nothing is the one an operator repeats, so the button stays
  # shut until there is an answer either way.
  def handle_info(
        :download_check,
        %{assigns: %{download: %{state: :starting} = download}} = socket
      ) do
    cond do
      Artifact.download_started?(download.key) ->
        {:noreply, assign(socket, :download, %{state: :started})}

      download.tries + 1 >= @download_tries ->
        {:noreply, assign(socket, :download, %{state: :unstarted})}

      true ->
        Process.send_after(self(), :download_check, @download_check_ms)
        {:noreply, assign(socket, :download, %{download | tries: download.tries + 1})}
    end
  end

  def handle_info(:download_check, socket), do: {:noreply, socket}

  # A run moved. The message says only which row, because the row is the state:
  # reading it again is the one way a screen cannot show a number that never
  # existed. Both readers of the row read it here — the strip above and the
  # table below — because a run that writes its counters while it works is a
  # table row that changes.
  def handle_info({:sync_run_changed, _run_id}, socket) do
    {:noreply, socket |> refresh_progress() |> assign_rows()}
  end

  def handle_info(:progress, socket) do
    {:noreply, refresh_progress(socket)}
  end

  defp refresh_progress(socket) do
    refreshed = assign_progress(socket)
    # A download that started said so in the note; the next tick takes the note
    # away, because it is news and not furniture.
    refreshed =
      if refreshed.assigns.download.state == :started,
        do: assign(refreshed, :download, %{state: :idle}),
        else: refreshed

    # A run that just ended is the one moment the slow numbers are wrong in a
    # way an operator notices: the strip is gone and the row still says
    # "running". Catching the table up here costs one read, once per run.
    if socket.assigns.running && is_nil(refreshed.assigns.running) do
      assign_stats(refreshed)
    else
      refreshed
    end
  end

  # An administrator decides how long the overview waits for the totals to move;
  # a zero or negative value would mean a request loop, so a nonsense value
  # falls back to the built-in cadence.
  defp stats_refresh_ms do
    case Settings.dashboard_refresh_seconds() do
      seconds when is_integer(seconds) and seconds > 0 -> seconds * 1000
      _nonsense -> @stats_seconds * 1000
    end
  end

  # Every event is a name and a handler. The clauses are grouped by the card
  # they touch, and each group is its own function: the score of this one is the
  # number of areas on the dashboard, not the number of buttons.
  @menu_events ~w(toggle_menu close_menu space_query)
  @sync_events ~w(snapshot sync_content toggle_pause)
  @costly_events ~w(ask_full_sync full_sync sync_space ask_cancel_sync cancel_sync cancel_queued dismiss_confirm)
  @export_events ~w(prepare_export start_download)

  @impl true
  def handle_event(event, params, socket) when event in @menu_events,
    do: menu_event(event, params, socket)

  def handle_event(event, params, socket) when event in @sync_events,
    do: sync_event(event, params, socket)

  def handle_event(event, params, socket) when event in @costly_events,
    do: costly_event(event, params, socket)

  def handle_event(event, params, socket) when event in @export_events,
    do: export_event(event, params, socket)

  defp menu_event("toggle_menu", params, socket), do: toggle_menu(params, socket)
  defp menu_event("close_menu", params, socket), do: close_menu(params, socket)
  defp menu_event("space_query", params, socket), do: space_query(params, socket)

  defp sync_event("snapshot", params, socket), do: snapshot(params, socket)
  defp sync_event("sync_content", params, socket), do: sync_content(params, socket)
  defp sync_event("toggle_pause", params, socket), do: toggle_pause(params, socket)

  defp costly_event("ask_full_sync", params, socket), do: ask_full_sync(params, socket)
  defp costly_event("full_sync", params, socket), do: full_sync(params, socket)
  defp costly_event("sync_space", params, socket), do: sync_space(params, socket)
  defp costly_event("ask_cancel_sync", params, socket), do: ask_cancel_sync(params, socket)
  defp costly_event("cancel_sync", params, socket), do: cancel_sync(params, socket)
  defp costly_event("cancel_queued", params, socket), do: cancel_queued(params, socket)
  defp costly_event("dismiss_confirm", params, socket), do: dismiss_confirm(params, socket)

  defp export_event("prepare_export", params, socket), do: prepare_export(params, socket)
  defp export_event("start_download", params, socket), do: start_download(params, socket)

  # One dropdown, so a single name: opening it twice closes it, Escape closes
  # it, and a click anywhere else does too.
  defp toggle_menu(%{"menu" => menu}, socket) do
    open = if socket.assigns.open_menu == menu, do: nil, else: menu
    {:noreply, assign(socket, :open_menu, open)}
  end

  defp close_menu(_params, socket) do
    {:noreply, socket |> assign(open_menu: nil, space_query: "") |> assign(spaces_like(""))}
  end

  defp space_query(%{"space" => query}, socket) do
    {:noreply, socket |> assign(:space_query, query) |> assign(spaces_like(query))}
  end

  defp snapshot(_params, socket) do
    case SpaceScope.refusal() do
      :ok ->
        queued =
          Sync.enqueue(SnapshotWorker, %{
            "trigger" => requested_by(socket),
            "scope" => "the whole site, what changed"
          })

        {:noreply, notice(socket, queued, "A sync of what changed")}

      # Queueing it would only cancel it a second later, and a `cancelled` row
      # in the job list does not tell the person what to press next.
      {:error, :no_spaces_chosen} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "This tool has no spaces chosen yet, so a sync would read the whole " <>
             "site. Choose the spaces to mirror on the Desktop screen first."
         )}
    end
  end

  # What changed upstream, and nothing about the people who wrote it: no group
  # membership, no account statuses, no faces. A group's membership is one
  # request per fifty people, so on a site whose biggest group is the whole
  # staff the ordinary press spends the run there — this one reads the pages and
  # leaves the next ordinary pull to settle the people.
  defp sync_content(_params, socket) do
    case SpaceScope.refusal() do
      :ok ->
        queued =
          Sync.enqueue(SnapshotWorker, %{
            "mode" => "incremental",
            "identities" => "skip",
            "trigger" => requested_by(socket),
            "scope" => "the whole site, what changed — without users and groups"
          })

        {:noreply, notice(socket, queued, "A sync of what changed, without users and groups")}

      {:error, :no_spaces_chosen} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "This tool has no spaces chosen yet, so a sync would read the whole " <>
             "site. Choose the spaces to mirror on the Desktop screen first."
         )}
    end
  end

  # Pause and resume are the same switch read both ways: what it stops is the
  # site calls, so it is written as the setting it is and audited like any other
  # change to the deployment.
  defp toggle_pause(_params, socket) do
    paused? = not Settings.sync_paused?()

    {:ok, _applied} =
      Settings.update(%{"sync.paused" => paused?}, {:user, socket.assigns.current_user})

    {:noreply,
     socket
     |> assign(paused?: paused?)
     |> put_flash(:info, paused_message(paused?))}
  end

  defp paused_message(true),
    do: "Confluence calls are paused. Nothing is read from the site until you resume."

  defp paused_message(false), do: "Confluence calls resume at the next run."

  # The presses that cost something ask first, in the page rather than in a
  # browser dialog. The question carries the action's own event and values, so
  # the handler that does the work does not know it was asked.
  defp ask_full_sync(_params, socket) do
    {:noreply,
     assign(socket, :confirm, %{
       title: "Re-sync every page and attachment, changed or not?",
       label: "Re-sync everything",
       event: "full_sync"
     })}
  end

  defp ask_cancel_sync(%{"run_id" => run_id}, socket) do
    {:noreply,
     assign(socket, :confirm, %{
       title: "Stop this run now?",
       body: "The page in flight rolls back; the pages already written stay.",
       label: "Stop the run",
       event: "cancel_sync",
       params: %{"run_id" => run_id},
       danger?: true
     })}
  end

  defp dismiss_confirm(_params, socket), do: {:noreply, assign(socket, :confirm, nil)}

  defp full_sync(_params, socket) do
    queued =
      Sync.enqueue(SweepWorker, %{
        "trigger" => "#{requested_by(socket)}, re-reading everything",
        "scope" => "every space"
      })

    {:noreply,
     socket |> assign(:confirm, nil) |> notice(queued, "A full re-read, one space at a time")}
  end

  defp sync_space(%{"key" => key}, socket) do
    queued = Sync.enqueue(SpaceWorker, %{"space_key" => key, "trigger" => requested_by(socket)})

    socket
    |> assign(open_menu: nil, space_query: "")
    |> assign(spaces_like(""))
    |> notice(queued, "A refresh of #{key}")
    |> then(&{:noreply, &1})
  end

  # A queued job is only useful if the operator can find it again: the notice
  # names it and links to its row on Jobs, where the worker's own record is.
  defp notice(socket, {:ok, job}, what) do
    socket
    |> assign(:queued, %{job: job, what: what})
    |> put_flash(:info, "#{what} is queued.")
  end

  defp notice(socket, {:error, reason}, what) do
    put_flash(socket, :error, "Could not queue #{String.downcase(what)}: #{inspect(reason)}")
  end

  # A cancel either exits the process doing the work (this node) or records the
  # request for a run elsewhere; either way the table shows the status on the
  # next tick.
  defp cancel_sync(%{"run_id" => run_id}, socket) do
    socket = assign(socket, :confirm, nil)

    case Sync.cancel(run_id, {:user, socket.assigns.current_user}) do
      {:ok, _run} ->
        {:noreply,
         socket
         |> put_flash(:info, "Cancelling: the run is being stopped now.")
         |> load()}

      {:error, :not_running} ->
        {:noreply, socket |> put_flash(:error, "That run is not running any more.") |> load()}
    end
  end

  # A queued job has not started, so dropping it is a queue operation: it never
  # becomes a run, and nothing has to be interrupted.
  defp cancel_queued(%{"id" => id}, socket) do
    case Sync.cancel_queued(String.to_integer(id), {:user, socket.assigns.current_user}) do
      {:ok, _job} ->
        {:noreply,
         socket
         |> put_flash(:info, "Dropped from the queue: that sync will not run.")
         |> load()}

      {:error, :not_queued} ->
        {:noreply,
         socket
         |> put_flash(:error, "That one already started, so it is a run now. Its line is above.")
         |> load()}
    end
  end

  # The menu's list is a database answer: name or key contains the words typed,
  # a window of twenty, alphabetical. Nothing is filtered in the browser. When
  # the window is not the whole answer the panel says so, and points at the
  # screen that pages through all of them.
  defp spaces_like(query) do
    [
      sync_spaces: Mirror.list_spaces(query: query, limit: @space_window),
      sync_spaces_more?: Mirror.count_listed_spaces(query: query) > @space_window
    ]
  end

  # What the find box in "sync one space" offers: the name a reader looks for
  # and the key they recognise, nothing else.
  defp space_options(spaces) do
    Enum.map(spaces, &%{value: &1.key, label: &1.name, badge: &1.key})
  end

  # What the running run is doing, in numbers that move: the counters are
  # written by the sync as it counts, `Traffic` keeps what the calls cost, and
  # this page re-reads both every few seconds.
  defp progress(nil), do: nil

  defp progress(run) do
    traffic = Traffic.summary()
    stats = run.stats || %{}
    elapsed_s = max(DateTime.diff(DateTime.utc_now(), run.started_at, :second), 1)
    {counted_label, counted} = SyncRun.counted(run)

    %{
      phase: phase_label(Map.get(stats, "phase")),
      mode: SyncRun.mode_label(run.mode),
      trigger: Map.get(stats, "trigger") || "the schedule",
      running_for: Time.duration(run.started_at, DateTime.utc_now()),
      counted_label: counted_label,
      counted: counted,
      counted_icon: if(counted_label == "Pages", do: "hero-document-text", else: "hero-users"),
      requests: traffic.requests,
      bytes: traffic.bytes,
      retries: traffic.retries,
      failed: traffic.failed,
      pace: "#{Float.round(counted / elapsed_s, 1)} #{String.downcase(counted_label)}/s"
    }
  end

  # The steps a run walks, in the order `Sync` walks them: a table, because the
  # sentence for a phase is data, not a decision. Every phase `Sync.record_phase/2`
  # writes has a sentence here, or the strip shows the raw key.
  @phases %{
    "people" => "reading identities and their groups",
    "spaces" => "reading spaces",
    "pages" => "reading pages",
    "details" => "reading page bodies, comments, files and restrictions",
    "groups" => "reading who is in which group",
    "accounts" => "checking the site's accounts"
  }

  # The site's number beside ours. It is a *difference* only where the mirror has
  # actually flagged pages absent, which is the set `/admin/upstream` reviews —
  # subtracting the last check's total from today's would count every page
  # imported since that check (6,498 on a mirror checked four days ago) as "not
  # in Confluence", and every page of a space the check never settled with it.
  defp pages_hint(%{absent: absent}) when absent > 0,
    do: "#{grouped(absent)} not in Confluence"

  defp pages_hint(%{named: named, at: at}),
    do: "Confluence named #{grouped(named)} #{Time.ago(at)}"

  defp grouped(count) do
    count
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp phase_label(nil), do: "talking to the site"
  defp phase_label(phase), do: Map.get(@phases, phase, phase)

  # A number a run never counted is not zero: zero means it looked and found
  # none, a dash means the question was not asked.
  defp page_number(true, count), do: count
  defp page_number(false, _count), do: "—"

  # "58 GB free of 926 GB on /data": the sentence an operator reads when a sync
  # is about to run out of room.
  defp device_line(%{device: nil}), do: "the device did not report its size"

  defp device_line(%{device: device}) do
    "#{human_bytes(device.free_bytes)} free of #{human_bytes(device.total_bytes)} on #{device.mount}"
  end

  defp table_line([]), do: "per-table sizes are not reported by this store"

  defp table_line(tables) do
    "biggest: " <>
      Enum.map_join(tables, ", ", fn {name, bytes} -> "#{name} #{human_bytes(bytes)}" end)
  end

  # Postgres says what it uses and never what is left, so a bar is only honest
  # when the deployment told us how big the volume is.
  defp database_percent(_database, capacity) when not is_integer(capacity), do: nil

  defp database_percent(%{tablespace_bytes: used}, capacity) do
    round(used * 100 / capacity)
  end

  defp database_line(%{bytes: bytes, tablespace_bytes: on_disk}, nil) do
    "#{human_bytes(bytes)} database, " <>
      "#{human_bytes(on_disk)} in the default tablespace (WAL and any other database in it)"
  end

  defp database_line(%{bytes: bytes}, capacity) do
    "#{human_bytes(bytes)} database of a #{human_bytes(capacity)} volume"
  end

  # The third colour on a bar: how much of the device this deployment accounts
  # for. A device that did not report its size gets no colour — a share of an
  # unknown whole is a guess, and a bar that guesses is worse than no bar.
  defp share_percent(_bytes, total) when not is_integer(total), do: nil
  defp share_percent(_bytes, total) when total <= 0, do: nil

  defp share_percent(bytes, total),
    do: (bytes * 100 / total) |> Float.round(1) |> min(100)

  # "2.8 GB free of 16 GB" — memory is read the way a disk is, and the mirror's
  # own heap sits underneath it, because that is the part a sync grows.
  defp memory_line(%{available_bytes: available, total_bytes: total}) do
    "#{human_bytes(available)} available of #{human_bytes(total)}"
  end

  # The audit log answers "who asked for this?" for every run, so a manual one
  # carries the address of the admin who pressed the button.
  defp requested_by(socket) do
    case socket.assigns[:current_user] do
      nil -> "the admin dashboard"
      user -> "the admin dashboard, by #{user.email}"
    end
  end

  defp load(socket), do: socket |> assign_stats() |> assign_progress()

  # Everything that changes slowly enough to be read on the configured interval:
  # the totals, the run table, the audit tail, the recent pages, and what this
  # node occupies.
  defp assign_stats(socket) do
    socket
    |> assign_rows()
    |> assign(
      paused?: Settings.sync_paused?(),
      stats: Mirror.stats(),
      # What this node occupies and the room beside it: the mount is the last
      # measurement (a walk of every attachment file, once a minute), the
      # database a catalogue lookup on this tick.
      resources: Resources.mount(),
      database: Resources.database(),
      database_capacity: Resources.database_capacity(),
      memory: Resources.memory(),
      # The shell's switcher draws a window of the directory, so the dashboard
      # sends a window.
      spaces: Mirror.list_spaces(limit: Plugs.SiteContext.switcher_limit()),
      audit: Audit.recent(18),
      recent_pages: Mirror.recent_pages(8),
      last_sync: Sync.last_successful_run(),
      # What the site counts, from the last check that asked it. The number here
      # is what the mirror holds; without this one, "are these the same?" is a
      # question only a full re-read could answer.
      upstream: upstream_pages()
    )
  end

  # The run table alone, which a live run asks for: queue and history are one
  # list, because what waits is what an operator can still stop and it reads
  # next to what already ran.
  defp assign_rows(socket) do
    assign(socket, rows: sync_rows(Sync.queued(), Sync.recent_runs(@runs_shown)))
  end

  defp upstream_pages do
    case ReconcileRun.last_finished() do
      nil ->
        nil

      run ->
        summary = ReconcileRun.summary(run)

        %{
          named: summary.named,
          at: run.finished_at,
          at_odds: summary.at_odds,
          # What the mirror says right now, which is the number the review
          # screen lists: a check that ran days ago cannot answer for it.
          absent: Mirror.count_absent()
        }
    end
  end

  # The one thing that moves by the second: the run in flight. Only ever zero or
  # one, because the mirror runs one sync at a time.
  defp assign_progress(socket) do
    # A "running" run whose node is gone would otherwise sit at the top of this
    # table forever. The check is one advisory-lock probe while a sync runs and
    # one indexed select while none does.
    Sync.abandon_abandoned_runs()

    running = Sync.current_run()

    assign(socket, running: running, progress: progress(running))
    |> assign_export()
  end

  # The prepared archive, read on the same tick as the run strip. Building it
  # takes minutes and the screen is where an operator waits for it, so the
  # button, its label and the note under the header all come from this state.
  defp assign_export(socket) do
    assign(socket, export: Export.site_artifact() |> Artifact.status())
  end

  # One build at a time. A press while somebody else's build runs starts
  # nothing — the note says whose build it is, and the tick keeps the count up
  # to date until it is ready to download.
  defp prepare_export(_params, socket) do
    scope = socket.assigns.current_scope

    Artifact.prepare(Export.site_artifact(),
      by: operator(socket),
      # An archive is offered again only while the content it copied is the
      # content in force: an update to any page, space or attachment — or a
      # setting that changes what an archive holds — is a new build.
      version: Export.site_archive_version(),
      build: fn emit -> emit_site_archive(scope, emit) end
    )

    {:noreply, assign_export(socket)}
  end

  # The browser starts the download itself (the hook hands it the keyed URL), so
  # all that is left here is to watch for the request arriving.
  defp start_download(%{"key" => key}, socket) when is_binary(key) and byte_size(key) in 1..64 do
    Process.send_after(self(), :download_check, @download_check_ms)
    {:noreply, assign(socket, :download, %{state: :starting, key: key, tries: 0})}
  end

  defp start_download(_params, socket), do: {:noreply, socket}

  defp operator(socket) do
    case socket.assigns[:current_user] do
      nil -> nil
      user -> user.email
    end
  end

  # The archive as the artifact writes it: one batch of the zip at a time, so
  # the build costs one entry of memory however large the mirror is.
  defp emit_site_archive(%Scope{} = scope, emit) do
    scope
    |> Export.site_archive()
    |> Zip.chunks()
    |> Enum.each(fn chunk -> emit.(IO.iodata_to_binary(chunk)) end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      live={@socket}
      spaces={@spaces}
      last_sync_run={@last_sync_run}
      mirror_name={@mirror_name}
      mirror_url={@mirror_url}
      mirror_host={@mirror_host}
      mirror_source={@mirror_source}
      page_title="Admin"
      sidebar?={false}
    >
      <:subnav>
        <.admin_nav current={:overview} />
      </:subnav>

      <.admin_header
        title="Overview"
        subtitle="Freshness, sync runs and recent activity. The sync and audit logs keep the detail."
      >
        <:actions>
          <%!-- Two readings of one press, as a `join`: the left half is what
          "sync" means (copy what changed), and the caret holds the one that
          costs what the first sync cost. A forced re-read is never the default
          and never a second button of equal weight beside it. --%>
          <div class="join">
            <button
              type="button"
              id="sync-now"
              phx-click="snapshot"
              phx-disable-with="Queueing…"
              class="btn btn-primary btn-sm join-item gap-1.5"
            >
              <.icon name="hero-arrow-path" class="size-4" /> Sync now
            </button>
            <.more_menu
              id="sync-now-more"
              label="More ways to sync the site"
              note="Each entry says what it reads — they differ by hours on a large site."
              caret_class="btn btn-primary btn-sm join-item border-l border-primary-content/20"
            >
              <button
                type="button"
                id="sync-now-content"
                phx-click="sync_content"
                phx-disable-with="Queueing…"
                class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
              >
                <.icon name="hero-document-arrow-down" class="mt-0.5 size-4 shrink-0" />
                <span class="flex flex-col">
                  <span>New content only</span>
                  <span class="text-xs text-base-content/70">
                    What changed upstream — no group membership, no account statuses, no faces.
                  </span>
                </span>
              </button>
              <button
                type="button"
                id="sync-now-force"
                phx-click="ask_full_sync"
                phx-disable-with="Queueing…"
                class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
              >
                <.icon name="hero-arrow-path-rounded-square" class="mt-0.5 size-4 shrink-0" />
                <span class="flex flex-col">
                  <span>Re-sync everything</span>
                  <span class="text-xs text-base-content/70">
                    Every page and attachment is fetched again, changed or not.
                  </span>
                </span>
              </button>
            </.more_menu>
          </div>
          <%!-- Stopping the site calls is the other half of "Sync now", and the
          one an operator reaches for first when something upstream is wrong:
          it belongs beside it, not on a preferences screen. --%>
          <button
            type="button"
            id="sync-pause-toggle"
            phx-click="toggle_pause"
            class={["btn btn-sm gap-1.5", if(@paused?, do: "btn-warning", else: "btn-outline")]}
          >
            <.icon name={if(@paused?, do: "hero-play", else: "hero-pause")} class="size-4" />
            {if @paused?, do: "Resume Confluence calls", else: "Pause Confluence calls"}
          </button>
          <%!-- The same shape as the search screen's filter menus: the button
          opens a panel whose find box takes the keyboard, and the list is
          narrowed in the database, not in the browser. --%>
          <div
            :if={@spaces != []}
            id="sync-space-menu"
            class={[
              "dropdown dropdown-end",
              if(@open_menu == "sync-space", do: "dropdown-open", else: "dropdown-close")
            ]}
            phx-click-away={@open_menu == "sync-space" && "close_menu"}
            phx-window-keydown={@open_menu == "sync-space" && "close_menu"}
            phx-key="Escape"
          >
            <button
              type="button"
              phx-click="toggle_menu"
              phx-value-menu="sync-space"
              aria-expanded={@open_menu == "sync-space"}
              aria-haspopup="true"
              class="btn btn-outline btn-sm gap-1.5"
            >
              Sync one space <.icon name="hero-chevron-down" class="size-3 opacity-40" />
            </button>
            <div
              :if={@open_menu == "sync-space"}
              id="sync-space-panel"
              class="dropdown-content z-50 w-72 rounded-box border border-base-300 bg-base-100 p-2 shadow-lg"
            >
              <.searchable_select
                id="sync-space"
                name="space"
                query={@space_query}
                options={space_options(@sync_spaces)}
                placeholder="Find a space"
                empty="No space matches"
                change_event="space_query"
                submit_event="space_query"
                select_event="sync_space"
                value_param="key"
                pending="Queueing…"
              />
              <p :if={@sync_spaces_more?} class="mt-1 px-1 text-[11px] text-base-content/70">
                More spaces match — type more of the name, or <a
                  href={~p"/admin/spaces?q=#{@space_query}"}
                  class="link"
                >see them all</a>.
              </p>
            </div>
          </div>
          <a :if={admin_dashboard?()} href="/admin/runtime" class="link text-xs">LiveDashboard</a>
          <%!-- The whole mirror as one folder of files. It comes last and
          behind a divider because it is not a sync: it reads what is already
          mirrored and asks the server for nothing but the bytes. --%>
          <span aria-hidden="true" class="mx-1 h-6 w-px bg-base-300/70"></span>
          <%= if Settings.export_prepared?() do %>
            <.prepared_export export={@export} download={@download} hint={export_hint()} />
          <% else %>
            <a
              href="/admin/export/site.zip"
              id="export-site"
              download
              phx-hook=".ExportDownload"
              aria-disabled={to_string(download_busy?(@download))}
              class={[
                "btn btn-outline btn-sm gap-1.5",
                download_busy?(@download) && "pointer-events-none opacity-60"
              ]}
              title={export_hint()}
            >
              <.icon
                name={
                  if download_busy?(@download), do: "hero-arrow-path", else: "hero-arrow-down-tray"
                }
                class={["size-4", download_busy?(@download) && "animate-spin"]}
              />
              {if download_busy?(@download), do: "Starting…", else: "Static site"}
            </a>
          <% end %>
        </:actions>
      </.admin_header>

      <%!-- A prepared archive takes minutes, so the press that starts it has to
      be answered immediately and the wait has to be visible: what it is doing,
      how much is written, and whose build it is when it is not yours. The same
      strip answers a download press, which is otherwise a press that nothing
      visibly acknowledges until the file appears. --%>
      <p
        :if={export_note(@export, @download)}
        id="export-note"
        role="status"
        aria-live="polite"
        class="mb-3 rounded-lg border border-base-300/70 bg-base-100 px-3 py-2 text-xs text-base-content/70"
      >
        {export_note(@export, @download)}
      </p>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ExportDownload">
        // A download is a request of its own: the browser makes it and tells the
        // page nothing, so the page hands it a key and the request says, when it
        // arrives, that it is the one that arrived — see
        // ConfluencePhxMirror.Export.Artifact. Until then the button stays shut,
        // because an unacknowledged press is the press an operator repeats.
        export default {
          mounted() {
            this.el.addEventListener("click", event => this.pressed(event))
          },
          pressed(event) {
            if (this.busy || this.el.getAttribute("aria-disabled") === "true") {
              event.preventDefault()
              return
            }

            this.busy = true
            event.preventDefault()

            const url = new URL(this.el.href, window.location.href)
            const key = Date.now().toString(36) + Math.random().toString(36).slice(2, 8)
            url.searchParams.set("export", key)

            this.pushEvent("start_download", {key: key})

            const download = document.createElement("a")
            download.href = url.toString()
            download.download = ""
            download.click()
          },
          updated() {
            // The server let go (the request arrived, or gave up waiting): the
            // press is available again.
            if (this.el.getAttribute("aria-disabled") !== "true") this.busy = false
          }
        }
      </script>

      <.job_notice
        :if={@queued}
        job={@queued.job}
        what={@queued.what}
        id="dashboard-job-queued"
      />

      <%!-- Paused is not an error, and it is not invisible either: nothing is
      being read from the site, so every number below is as old as the last
      run. The way out is one click. --%>
      <div
        :if={@paused?}
        id="sync-paused"
        class="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-lg bg-warning/15 px-3 py-2 text-xs"
      >
        <span class="max-w-3xl">
          <span class="font-medium">Confluence calls are paused.</span>
          Runs are refused, queued jobs wait, and reader pages keep serving what was mirrored
          before the pause — so the numbers here are as old as the last run.
        </span>
        <button
          type="button"
          id="sync-resume"
          phx-click="toggle_pause"
          class="btn btn-warning btn-xs shrink-0 gap-1.5"
        >
          <.icon name="hero-play" class="size-3.5" /> Resume Confluence calls
        </button>
      </div>

      <p
        :if={Source.demo?(@mirror_source)}
        class="mt-4 max-w-3xl rounded-lg bg-warning/15 px-3 py-2 text-[11px] text-base-content/70"
      >
        Demo data: this mirror reads a sample snapshot bundled with the application, so nothing here was mirrored from a real Confluence site. Set
        <code>CM_SOURCE=http</code>
        with site and token settings to mirror a live one.
      </p>

      <%!-- A run in flight is the one thing an operator watches, and a run is
      long: the numbers below are re-read every five seconds, so they move. --%>
      <section
        :if={@progress}
        id="sync-progress"
        class="mt-4 rounded-xl border border-primary/30 bg-primary/5 px-4 py-3"
      >
        <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
          <span class="loading loading-spinner loading-xs text-primary"></span>
          <h2 class="text-sm font-semibold">Syncing now</h2>
          <span id="sync-phase" class="badge badge-primary badge-xs badge-outline">
            {@progress.phase}
          </span>
          <span class="text-[11px] text-base-content/70">
            {@progress.mode} sync, started by {@progress.trigger}, running for {@progress.running_for}
          </span>
        </div>
        <div class="mt-2 flex flex-wrap items-center gap-x-5 gap-y-1">
          <.stat
            label={@progress.counted_label}
            value={@progress.counted}
            icon={@progress.counted_icon}
          />
          <.stat label="Calls" value={@progress.requests} icon="hero-bolt" />
          <.stat label="Data" value={human_bytes(@progress.bytes)} icon="hero-circle-stack" />
          <.stat label="Retries" value={@progress.retries} icon="hero-arrow-path" />
          <.stat
            :if={@progress.failed > 0}
            label="Failed"
            value={@progress.failed}
            icon="hero-exclamation-triangle"
          />
          <.stat label="Pace" value={@progress.pace} icon="hero-clock" />
        </div>
      </section>

      <%!-- Four numbers, one strip: they are read together, and a tile each buys
      nothing but height. One line from `sm` up, two columns on a phone. --%>
      <section
        id="overview-stats"
        class="mt-4 grid grid-cols-2 gap-x-4 gap-y-1 rounded-xl border border-base-300/70 bg-base-100 px-3 py-2 sm:mt-5 sm:flex sm:flex-wrap sm:items-center sm:gap-x-5 sm:px-4"
      >
        <.stat label="Pages" value={@stats.pages} icon="hero-document-text">
          <:hint :if={@upstream && @upstream.named > 0}>
            {pages_hint(@upstream)}
          </:hint>
        </.stat>
        <.stat label="Attachments" value={@stats.attachments} icon="hero-paper-clip" />
        <.stat label="Labels" value={@stats.labels} icon="hero-tag" />
        <.stat
          label="Freshness"
          value={
            if @last_sync,
              do: Time.ago(@last_sync.finished_at || @last_sync.started_at),
              else: "never"
          }
          icon="hero-arrow-path"
        >
          <:hint :if={@last_sync}>
            <.local_time at={@last_sync.finished_at} />
          </:hint>
        </.stat>
      </section>

      <%!-- What the box costs: the mount the attachments live on, the room left
      on that device, and the database behind it. A deployment usually keeps the
      database on another machine, so it is a figure rather than a share.

      These are the point-in-time figures, mirror-specific ones included (the
      blob mount, the database). The header's one way into the BEAM's own
      dashboard has the same numbers as graphs with history when the deployment
      mounts it; its memory figure counts *free*, ours counts *available*. --%>
      <.section
        id="resources"
        title="Resources"
        subtitle="What this node occupies, and the room left beside it."
      >
        <div class="grid gap-3 sm:grid-cols-3">
          <.resource_meter
            id="resources-blob-mount"
            label="Data mount"
            value={@resources.used_bytes}
            percent={@resources.device && @resources.device.percent}
            share={
              @resources.device && share_percent(@resources.used_bytes, @resources.device.total_bytes)
            }
            detail={device_line(@resources)}
            note={"#{@resources.files} files, measured #{Time.ago(@resources.measured_at)}"}
            hint={@resources.path}
          />
          <.resource_meter
            id="resources-database"
            label={ConfluencePhxMirror.Resources.database_label()}
            value={@database.bytes}
            percent={database_percent(@database, @database_capacity)}
            share={share_percent(@database.bytes, @database_capacity)}
            detail={database_line(@database, @database_capacity)}
            note={table_line(@database.tables)}
            hint="size from the store itself; a percentage needs CM_DATABASE_CAPACITY_GB"
          />
          <.resource_meter
            id="resources-memory"
            label="Memory"
            value={@memory.used_bytes}
            percent={@memory.percent}
            share={share_percent(@memory.beam_bytes, @memory.total_bytes)}
            detail={memory_line(@memory)}
            note={"this VM: #{human_bytes(@memory.beam_bytes)}"}
            hint="the machine's memory, and the part of it this node holds"
          />
          <%!-- memsup samples on its own schedule; before its first sample there
          is a figure nobody should invent. --%>
          <p
            :if={is_nil(@memory)}
            id="resources-memory"
            class="rounded-lg border border-base-300/70 bg-base-100 px-3 py-2 text-[11px] text-base-content/60"
          >
            Memory: the system has not reported it yet.
          </p>
        </div>
      </.section>

      <.section title="Sync runs">
        <:actions>
          <%!-- The table is a window of eight; the database keeps every run.
          These two links are the way out of the window: a file the spreadsheet
          opens, and the same history as JSON lines for a script. Both stream
          from Postgres as the file downloads, so a hundred thousand runs cost
          a batch of memory, not a hundred thousand rows. --%>
          <a
            id="sync-runs-export-csv"
            href={~p"/admin/sync-runs/export?format=csv"}
            title="Download every sync run as CSV, streamed from the database"
            class="btn btn-ghost btn-xs gap-1"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> All runs (CSV)
          </a>
          <a
            id="sync-runs-export-jsonl"
            href={~p"/admin/sync-runs/export?format=jsonl"}
            title="Every sync run as JSON lines — one run per line, for a script"
            class="btn btn-ghost btn-xs gap-1"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> JSONL
          </a>
        </:actions>
        <.data_table id="sync-runs" rows={@rows}>
          <:head>
            <th title="The run's number: the id the audit log and the API name">Run</th>
            <th>When</th>
            <th title="How the run was asked for, and by whom">Mode</th>
            <th title="What the run covered: the whole site, one space or one page">Scope</th>
            <th>Status</th>
            <th>Duration</th>
            <th title="What the site listed for this run's window — not the mirror's size">
              Listed
            </th>
            <th title="Of those, the ones that had to be fetched and rendered">Changed</th>
            <th title="Of those, the ones already up to date and not fetched again">Unchanged</th>
            <th title="Pages whose comments, files and restrictions this run read — re-read because one of them changed, or caught up from the never-read backlog">
              Details
            </th>
            <th title="How many pages the mirror held when the run finished — the size the numbers to its left are a slice of">
              In mirror
            </th>
            <th>Attachments</th>
            <th>Errors</th>
            <th><span class="sr-only">Queue</span></th>
          </:head>
          <:row :let={row}>
            <td class="text-xs tabular-nums text-base-content/70">{row.run_id || "—"}</td>
            <td class="whitespace-nowrap text-xs">
              <.local_time at={row.at}>{Time.ago(row.at)}</.local_time>
            </td>
            <td class="text-xs">
              {row.mode}
              <%!-- A mode alone can read as a contradiction: the one-page runs are
              stored as "webhook", and one of them asked for on the command line
              would look like a delivery. The trigger beside it says who asked. --%>
              <span :if={row.trigger} class="block text-[11px] text-base-content/70">
                {row.trigger}
              </span>
              <span :if={row.members} class="block text-[11px] text-base-content/70">
                {row.members} members read
              </span>
              <%!-- A job tried more than once is still one press: saying so here
              keeps the run list and the jobs page telling the same story. --%>
              <span :if={row.attempts > 1} class="block text-[11px] text-warning">
                attempt {row.attempts}
              </span>
            </td>
            <td class="text-xs" title={row.scope}>{row.scope}</td>
            <td><span class={["badge badge-sm", status_class(row.status)]}>{row.status}</span></td>
            <td class="text-xs tabular-nums">{row.duration}</td>
            <td class="text-xs tabular-nums">{row.listed}</td>
            <td class="text-xs tabular-nums">{row.changed}</td>
            <td class="text-xs tabular-nums">{row.unchanged}</td>
            <td class="text-xs tabular-nums">{row.details}</td>
            <td class="text-xs tabular-nums">{row.total}</td>
            <td class="text-xs tabular-nums">{row.attachments}</td>
            <td class="max-w-[18rem] truncate text-xs text-error" title={row.error}>
              {row.error || "—"}
            </td>
            <td class="text-right">
              <%!-- Both actions sit in the row they act on: a run in flight is
              stopped, a job that has not started is dropped. --%>
              <button
                :if={row.status == "running"}
                type="button"
                id={"cancel-sync-#{row.run_id}"}
                phx-click="ask_cancel_sync"
                phx-value-run_id={row.run_id}
                phx-disable-with="Stopping…"
                title="Stop this run now: the page in flight rolls back and the pages already written stay"
                class="btn btn-warning btn-outline btn-xs gap-1"
              >
                <.icon name="hero-stop" class="size-4" /> Cancel
              </button>
              <%!-- Only a sync that has not started can be dropped: once it is a
              run, stopping it means exiting its process, which is the button
              beside this one. --%>
              <button
                :if={row.job_id}
                type="button"
                id={"cancel-queued-#{row.job_id}"}
                phx-click="cancel_queued"
                phx-value-id={row.job_id}
                phx-disable-with="Dropping…"
                title="Drop this sync from the queue: it will not run"
                class="btn btn-ghost btn-xs gap-1"
              >
                <.icon name="hero-x-mark" class="size-4" /> Drop
              </button>
            </td>
          </:row>
          <:empty>No sync runs yet.</:empty>
        </.data_table>
      </.section>

      <div class="mt-8 grid gap-6 xl:grid-cols-2">
        <.section title="Latest activity" class="mt-0">
          <:actions>
            <.link navigate={~p"/admin/audit"} class="link link-primary text-xs">
              Open the audit log →
            </.link>
          </:actions>
          <ul class="divide-y divide-base-300/60">
            <li :for={event <- @audit} class="flex items-baseline gap-3 py-2 text-xs">
              <span class="w-20 shrink-0 text-[11px] text-base-content/70">
                {Time.ago(event.inserted_at)}
              </span>
              <span class="min-w-0 flex-1 truncate">
                <span class="font-mono text-[11px] uppercase tracking-wide text-base-content/70">
                  {event.action}
                </span>
                <span class="ml-2 text-base-content/70">{event.actor_label || event.actor_type}</span>
              </span>
            </li>
            <li :if={@audit == []} class="py-2 text-xs text-base-content/70">
              Nothing has happened yet.
            </li>
          </ul>
        </.section>

        <.section title="Recently updated" class="mt-0">
          <:actions>
            <a href={~p"/recent"} class="link link-primary text-xs">All recent →</a>
          </:actions>
          <ul class="divide-y divide-base-300/60">
            <li :for={page <- @recent_pages} class="py-1.5">
              <.link
                href={
                  ConfluencePhxMirror.Mirror.URLs.page_path(
                    page.space_key,
                    page.confluence_id,
                    page.slug
                  )
                }
                class="flex items-baseline gap-2 text-xs hover:text-primary"
              >
                <span class="badge badge-ghost badge-xs">{page.space_key}</span>
                <span class="min-w-0 flex-1 truncate">{page.title}</span>
                <span class="shrink-0 text-[11px] text-base-content/70">
                  {Time.ago(page.external_updated_at)}
                </span>
              </.link>
            </li>
            <li :if={@recent_pages == []} class="py-2 text-xs text-base-content/70">
              Nothing mirrored yet.
            </li>
          </ul>
        </.section>
      </div>

      <.confirm_dialog
        :if={@confirm}
        title={@confirm.title}
        body={@confirm[:body]}
        label={@confirm.label}
        event={@confirm.event}
        params={@confirm[:params] || %{}}
        danger?={@confirm[:danger?] || false}
      />
    </Layouts.app>
    """
  end

  defp admin_dashboard? do
    Application.get_env(:confluence_phx_mirror, :admin_dashboard, false)
  end

  # What the download holds, according to the policy in force — the same
  # setting `Export.site_archive/2` reads, so the sentence cannot claim a policy
  # the archive does not follow.
  defp export_hint do
    if Settings.export_personal_spaces?() do
      "Every space, page and attachment as a static site, personal spaces included (an administrator turned that on)"
    else
      "Every shared space, page and attachment as a static site — personal spaces are left out (an administrator can include them)"
    end
  end

  # The prepared archive in its three states. Preparing is a press of its own
  # because the file does not exist yet: the wait is the work, and saying so is
  # what keeps a second press from starting a second build.
  defp prepared_export(%{export: :absent} = assigns) do
    ~H"""
    <button
      type="button"
      id="export-site"
      phx-click="prepare_export"
      phx-disable-with="Starting…"
      class="btn btn-outline btn-sm gap-1.5"
      title={@hint}
    >
      <.icon name="hero-arrow-down-tray" class="size-4" /> Prepare static site
    </button>
    """
  end

  defp prepared_export(%{export: {:building, _}} = assigns) do
    ~H"""
    <button type="button" id="export-site" disabled class="btn btn-outline btn-sm gap-1.5">
      <.icon name="hero-arrow-path" class="size-4 animate-spin" /> Preparing…
    </button>
    """
  end

  defp prepared_export(%{export: {:ready, %{bytes: bytes}}, download: download} = assigns) do
    busy? = download_busy?(download)

    assigns =
      assigns
      |> assign(:busy?, busy?)
      |> assign(:label, if(busy?, do: "Starting…", else: "Download " <> human_bytes(bytes)))

    ~H"""
    <a
      href="/admin/export/site.zip"
      id="export-site"
      download
      phx-hook=".ExportDownload"
      aria-disabled={to_string(@busy?)}
      class={[
        "btn btn-primary btn-sm gap-1.5",
        @busy? && "pointer-events-none opacity-60"
      ]}
      title={@hint}
    >
      <.icon
        name={if @busy?, do: "hero-arrow-path", else: "hero-arrow-down-tray"}
        class={["size-4", @busy? && "animate-spin"]}
      />
      {@label}
    </a>
    """
  end

  # A press is only worth blocking on if something unblocks it: the note says
  # what is happening, and the button is shut until the answer arrives.
  defp download_busy?(%{state: :starting}), do: true
  defp download_busy?(_download), do: false

  # What the note says, per state. `nil` leaves no element at all: the note is
  # news, not furniture. A download press speaks first — it is the press the
  # operator just made — and the archive's own state answers when there is none.
  defp export_note(_export, %{state: :starting}), do: "Starting the download…"
  defp export_note(_export, %{state: :started}), do: "The download started."

  defp export_note(_export, %{state: :unstarted}),
    do: "The download did not start. Press it again."

  defp export_note({:building, %{bytes: bytes} = building}, _download) do
    "Building the static site — #{human_bytes(bytes)} written so far.#{by(building)} You can keep working here; the download appears when it is done."
  end

  defp export_note({:ready, %{bytes: bytes, at: at} = ready}, _download) do
    "Ready: #{human_bytes(bytes)}, built #{Time.ago(at)}.#{by(ready)} Kept until the mirror changes; a download that stops can be resumed."
  end

  defp export_note(_idle, _download), do: nil

  defp by(%{by: nil}), do: ""
  defp by(%{by: who}), do: " Started by #{who}."

  # One list in the order an operator waits through it: what is queued, then
  # what already ran. Both kinds share a row shape, because a queued sync is a
  # line in the same table — with a button of its own — not a separate one.
  defp sync_rows(queued, runs) do
    Enum.map(queued, &queued_row/1) ++ Enum.map(runs, &run_row/1)
  end

  # Nothing has happened yet on a queued row, so the outcome columns say so
  # rather than claim a zero.
  defp queued_row(job) do
    %{
      run_id: nil,
      at: job.inserted_at,
      mode: job_mode(job),
      trigger: Map.get(job.args, "trigger"),
      scope: job_scope(job),
      status: queued_status(job.state),
      duration: "—",
      listed: "—",
      changed: "—",
      unchanged: "—",
      details: "—",
      members: nil,
      attempts: job.attempt,
      total: "—",
      attachments: "—",
      error: nil,
      job_id: job.id,
      dom_id: "queued-#{job.id}"
    }
  end

  defp run_row(run) do
    # The same numbers the audit entry records — one function, so the table and
    # the log cannot disagree about what a run did.
    numbers = SyncRun.summary(run)
    reads_pages? = SyncRun.reads_pages?(run)

    %{
      run_id: run.id,
      at: run.started_at,
      mode: SyncRun.mode_label(run.mode),
      # Who asked for the run, and why: the schedule, a delivery, a person.
      trigger: SyncRun.trigger(run),
      # A run from before the scope column was always a whole-site pull.
      scope: run.scope || "whole site",
      status: run.status,
      # A run that has not finished has no end to measure to, so it is measured
      # to now: the table says how long it has been going, which is the question
      # a reader has while it runs.
      duration: Time.duration(run.started_at, run.finished_at || DateTime.utc_now()),
      # What the site listed for this run's window, and of those, what had to be
      # fetched and what was already up to date. A run's numbers are its window,
      # not the mirror: the mirror's size is `Mirror.stats/0`, printed above.
      # An identities run reads no page, so its page columns are dashes and the
      # number it did move — the members it read — sits under its name.
      listed: page_number(reads_pages?, numbers.listed),
      changed: page_number(reads_pages?, numbers.changed),
      unchanged: page_number(reads_pages?, numbers.unchanged),
      details: page_number(reads_pages?, numbers.details),
      members: if(reads_pages?, do: nil, else: SyncRun.members(run)),
      total: numbers.in_mirror,
      attachments: page_number(reads_pages?, numbers.attachments),
      attempts: numbers.attempts,
      error: run.error,
      job_id: nil,
      dom_id: "sync-run-#{run.id}"
    }
  end

  # `mode` says how the job was asked for; `scope` says what it will touch, and
  # the two are separate columns so a finished run reads like a queued one.
  defp job_mode(%Oban.Job{worker: worker, args: args}) do
    cond do
      worker == inspect(SnapshotWorker) ->
        if args["mode"] == "snapshot", do: "snapshot", else: "incremental"

      worker == inspect(SpaceWorker) ->
        "space"

      worker == inspect(PageWorker) ->
        "page"

      true ->
        "sync"
    end
  end

  defp job_scope(%Oban.Job{args: args}) do
    cond do
      args["space_key"] -> "space #{args["space_key"]}"
      args["confluence_id"] -> "page #{args["confluence_id"]}"
      true -> "whole site"
    end
  end

  # Oban's own states are scheduling vocabulary ("available" means "waiting for
  # a free slot", "retryable" means "waiting for the next attempt"); the table
  # says what is true for the reader.
  defp queued_status("available"), do: "queued"
  defp queued_status("retryable"), do: "retrying"
  defp queued_status(state), do: state

  defp status_class("succeeded"), do: "badge-success"
  defp status_class("partial"), do: "badge-warning"
  defp status_class("failed"), do: "badge-error"
  defp status_class("cancelled"), do: "badge-neutral"
  defp status_class("running"), do: "badge-info"
  defp status_class("retrying"), do: "badge-warning"
  defp status_class(_), do: "badge-ghost"
end
