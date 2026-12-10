defmodule ConfluencePhxMirrorWeb.Admin.UpstreamLive do
  @moduledoc """
  Pages the mirror holds that Confluence did not name — the review before the trash.

  The direction matters and the screen says it at the top: these are pages that
  are *here* and gone *there*, the opposite of a page the mirror is missing.

  A sync that lists a whole space already trashes what the site no longer returns.
  This screen answers the other question, which a sync cannot: *what do we hold
  that the site never mentions at all?* A verify pass answers it by counting and
  naming ids (see `ConfluencePhxMirror.Sync.Reconcile`), so a whole site costs a
  couple of requests per space and no page reads.

  Nothing here is automatic. A listing can leave a page out because the token
  lost a permission, because a space was reorganised, or because somebody deleted
  it — so the operator reads the list and decides. Trashing a page here moves it
  to `/admin/trash`, where the retention policy eventually removes it for good.
  """

  use ConfluencePhxMirrorWeb, :live_view

  import ConfluencePhxMirrorWeb.AdminComponents

  alias ConfluencePhxMirror.{Jobs, Mirror, Settings}
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{ReconcileRun, ReconcileWorker, TrashAbsentWorker}
  alias ConfluencePhxMirror.Trash
  alias ConfluencePhxMirror.Trash.TrashAllAbsentWorker
  alias ConfluencePhxMirrorWeb.Admin.Paging

  # A mirror that lost a space can have thousands of absent pages, so the list is
  # a page of them with a filter over all of them; each space's own button takes
  # the rest.
  @per_page 25

  # A pass settles a space every few seconds and a site can have a thousand of
  # them. Showing the first fact at once and folding the rest into one redraw a
  # second is faster than a person reads and cheaper than a query per space.
  @refresh_ms 1_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(ConfluencePhxMirror.PubSub, ReconcileRun.topic())
    end

    {:ok,
     assign(socket,
       page_title: "Missing pages",
       refresh_timer: nil,
       refresh_pending?: false,
       q: "",
       page: 1
     )
     |> load()}
  end

  # Which page and which filter are the address, so the screen can be sent to a
  # colleague — and a check finishing does not send the reader back to page one.
  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       q: Paging.query(params),
       q_text: Paging.text(params),
       page: Paging.page_number(params["page"])
     )
     |> load()}
  end

  # A pass writes its facts one space at a time; the screen follows them instead
  # of asking the operator to reload and hope.
  @impl true
  def handle_info({:reconcile_observed, _run_id}, %{assigns: %{refresh_timer: nil}} = socket),
    do: {:noreply, refresh_now(socket)}

  def handle_info({:reconcile_observed, _run_id}, socket),
    do: {:noreply, assign(socket, :refresh_pending?, true)}

  def handle_info({:reconcile_finished, _run_id}, socket),
    do: {:noreply, refresh_now(socket)}

  def handle_info(:refresh_cooldown, socket) do
    socket = assign(socket, refresh_timer: nil)

    if socket.assigns.refresh_pending? do
      {:noreply, socket |> assign(:refresh_pending?, false) |> refresh_now()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("filter", %{"q" => q}, socket) do
    # Typed into, not navigated to: one history entry, not one per keystroke.
    {:noreply, push_patch(socket, to: ~p"/admin/upstream?#{[q: q, page: 1]}", replace: true)}
  end

  def handle_event("check", _params, socket) do
    {:noreply, queue_check(socket)}
  end

  def handle_event("trash_page", %{"id" => id}, socket) do
    {:noreply, move_page(socket, id)}
  end

  def handle_event("trash_space", %{"key" => key}, socket) do
    {:noreply, move_space(socket, key)}
  end

  # Everything the check found, in one go. It asks first: one click can move tens
  # of thousands of pages, and a confirmation is cheaper than an undo.
  def handle_event("trash_all", _params, %{assigns: %{confirm_trash_all: nil}} = socket) do
    {:noreply, assign(socket, :confirm_trash_all, socket.assigns.absent)}
  end

  def handle_event("trash_all", _params, socket) do
    {:noreply, move_all(socket)}
  end

  def handle_event("cancel_trash_all", _params, socket) do
    {:noreply, assign(socket, :confirm_trash_all, nil)}
  end

  defp move_page(socket, id) do
    with {page, space} <-
           Enum.find(socket.assigns.pages, fn {page, _} -> to_string(page.id) == id end),
         {:ok, _trashed} <- Trash.trash_page(actor(socket), page, space) do
      socket |> put_flash(:info, "“#{page.title}” moved to the trash.") |> load()
    else
      nil -> put_flash(socket, :error, "That page is no longer absent.")
      {:error, :not_found} -> put_flash(socket, :error, "That page is no longer here.")
    end
  end

  defp move_space(socket, key) do
    case Enum.find(socket.assigns.spaces, fn %{space: space} -> space.key == key end) do
      nil ->
        put_flash(socket, :error, "#{key} has nothing to move.")

      %{space: space, pages: absent} ->
        # A space can hold thousands of absent pages; the job takes them so the
        # click does not have to. `TrashAbsentWorker` is what moves them.
        %{"space_key" => space.key, "asked_by" => who(socket)}
        |> TrashAbsentWorker.new()
        |> Oban.insert()
        |> queued(
          socket,
          "Moving #{plural(absent, "page")} of #{space.key} to the trash. This runs in the background."
        )
    end
  end

  defp move_all(socket) do
    %{"asked_by" => who(socket)}
    |> TrashAllAbsentWorker.new()
    |> Oban.insert()
    |> queued(
      assign(socket, :confirm_trash_all, nil),
      "Moving #{plural(socket.assigns.absent, "page")} to the trash. " <>
        "This runs in the background."
    )
  end

  # A job that could not be queued says why, rather than leaving the click
  # looking like it worked; one that could is named, with the way to watch it.
  defp queued({:ok, job}, socket, message) do
    socket
    |> assign(:queued, %{job: job, what: message})
    |> put_flash(:info, "Queued as job #{job.id}.")
  end

  defp queued({:error, reason}, socket, _message),
    do: put_flash(socket, :error, "Could not start it: #{inspect(reason)}")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      live={@socket}
      spaces={@spaces_list}
      last_sync_run={@last_sync_run}
      mirror_name={@mirror_name}
      mirror_url={@mirror_url}
      mirror_host={@mirror_host}
      mirror_source={@mirror_source}
      page_title="Missing pages"
      sidebar?={false}
    >
      <:subnav>
        <.admin_nav current={:upstream} />
      </:subnav>

      <.admin_header
        title="Missing pages"
        subtitle="Gone from Confluence, still in this mirror."
      >
        <:actions>
          <button
            type="button"
            phx-click="check"
            id="check-upstream"
            class="btn btn-outline btn-sm"
            disabled={@paused?}
            title={if @paused?, do: "Confluence calls are paused — resume in Settings"}
          >
            Check Confluence
          </button>
        </:actions>
      </.admin_header>

      <.job_notice
        :if={@queued}
        job={@queued.job}
        what={@queued.what}
        id="upstream-job-queued"
      />

      <p
        :if={@paused?}
        id="upstream-paused"
        class="mt-4 max-w-3xl rounded-lg bg-warning/15 px-3 py-2 text-[11px]"
      >
        Confluence calls are paused, so this screen cannot ask the site whether a page is still
        there. What the last check found is below, as old as it is. <a
          href={~p"/admin/settings"}
          class="link"
        >Resume in Settings</a>.
      </p>

      <p
        :if={@in_flight}
        id="upstream-in-flight"
        class="mt-6 rounded-xl border border-info/40 bg-info/10 p-4 text-sm text-base-content/80"
      >
        <span class="font-semibold">Checking Confluence now.</span>
        <%= if @progress && @progress.settled > 0 do %>
          {@progress.settled} of {@spaces_count} spaces done — new findings appear below.<%= if @progress.failed > 0 do %>
            {@progress.failed} spaces could not be read.
          <% end %>
        <% else %>
          Starting. It only asks Confluence what it has — nothing is copied.
        <% end %>
      </p>

      <p
        :if={not @in_flight and not is_nil(@unfinished)}
        id="upstream-interrupted"
        class="mt-6 rounded-xl border border-warning/40 bg-warning/10 p-4 text-sm text-base-content/80"
      >
        <span class="font-semibold">The last check stopped early.</span>
        <%= if @progress && @progress.settled > 0 do %>
          It got through {@progress.settled} of {@spaces_count} spaces. Whatever it already found is
          below, and the next check carries on from there.
        <% else %>
          It stopped before finishing any space, so the next check starts over. Nothing below is
          new since then.
        <% end %>
      </p>

      <p
        :if={@absent == 0 and is_nil(@last_check) and not @in_flight and is_nil(@unfinished)}
        id="upstream-unchecked"
        class="mt-6 rounded-xl border border-warning/40 bg-warning/10 p-4 text-sm text-base-content/80"
      >
        <span class="font-semibold">Nobody has checked this against Confluence yet.</span>
        Until someone does, nobody knows which pages Confluence still has. Press “Check Confluence”
        — it only reads, and takes a while on a big site.
      </p>

      <div
        :if={@absent == 0 and not is_nil(@last_check) and not @in_flight}
        id="upstream-none"
        class="mt-6 rounded-xl border border-base-300/70 bg-base-100 p-4 text-sm text-base-content/70"
      >
        <p>
          <span class="font-semibold">Every page we hold is still on Confluence.</span>
          Last checked
          <.local_time at={@last_check.finished_at} />: {checked_sentence(@last_check, @summary)}
        </p>
        <p
          :if={@summary.counted == 0 and @summary.settled > 0}
          id="upstream-no-counts"
          class="mt-1 text-xs"
        >
          Confluence won't say how many pages a space has, so every space is compared page by page.
          That's why a check takes a while.
        </p>
        <p class="mt-1 text-xs">
          True as of that date, not for ever. A page deleted upstream appears here at the next check.
        </p>
      </div>

      <section :if={@spaces != []} class="mt-6">
        <h2 class="text-sm font-semibold">
          <span id="absent-total">{plural(@absent, "page")} in {plural(length(@spaces), "space")}</span>
          not in Confluence any more
        </h2>
        <p :if={@checked_at} class="mt-0.5 text-xs text-base-content/70">
          Confluence stopped listing them at the last check, <.local_time at={@checked_at} />.
          Missing can also mean Confluence hid the page from us, so nothing moves without you.
        </p>
        <p :if={is_nil(@checked_at)} class="mt-0.5 text-xs text-base-content/70">
          No finished check has confirmed this yet. Check again before acting on it.
        </p>
        <p class="mt-0.5 text-xs text-base-content/70">
          Moving them to the trash hides them here. Deleting for good happens later, on the Trash
          page.
        </p>

        <div class="mt-2 flex flex-wrap items-center gap-2">
          <button
            :if={is_nil(@confirm_trash_all)}
            type="button"
            phx-click="trash_all"
            id="trash-all"
            class="btn btn-outline btn-sm"
          >
            Move all {plural(@absent, "page")} to the trash
          </button>

          <div
            :if={@confirm_trash_all}
            id="confirm-trash-all"
            class="flex flex-wrap items-center gap-2"
          >
            <span class="text-sm">Move {plural(@confirm_trash_all, "page")} to the trash?</span>
            <button type="button" phx-click="trash_all" class="btn btn-warning btn-sm">
              Yes, move them
            </button>
            <button type="button" phx-click="cancel_trash_all" class="btn btn-ghost btn-sm">
              Cancel
            </button>
          </div>
        </div>

        <div class="mt-2 overflow-x-auto rounded-xl border border-base-300/70">
          <table class="table table-sm">
            <thead>
              <tr>
                <th>Space</th>
                <th class="text-right">Pages</th>
                <th>Missing since</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={entry <- @spaces} id={"space-#{entry.space.key}"}>
                <td class="max-w-72 truncate">
                  <span class="font-mono text-xs">{entry.space.key}</span>
                  <span class="ml-1 text-base-content/70">{entry.space.name}</span>
                </td>
                <td class="text-right tabular-nums">{entry.pages}</td>
                <td class="text-xs text-base-content/70">
                  <.local_time at={entry.since} />
                </td>
                <td class="text-right">
                  <button
                    type="button"
                    phx-click="trash_space"
                    phx-value-key={entry.space.key}
                    class="btn btn-ghost btn-xs"
                  >
                    Move all {entry.pages} to trash
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section :if={@pages_total > 0 or @q != ""} class="mt-8">
        <h2 class="text-sm font-semibold">The same pages, one by one</h2>

        <.list_filter
          id="absent-filter"
          value={@q_text}
          label="Filter the missing pages by title or space key"
          placeholder="Title or space key"
        />

        <p :if={@pages == []} id="no-absent-match" class="mt-2 text-xs">
          No missing page matches “{@q}”. The filter covers every one of them, not this page.
        </p>

        <div :if={@pages != []} class="mt-2 overflow-x-auto rounded-xl border border-base-300/70">
          <table class="table table-sm">
            <thead>
              <tr>
                <th>Page</th>
                <th>Space</th>
                <th>Missing since</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{page, space} <- @pages} id={"absent-#{page.id}"}>
                <td class="max-w-96 truncate">{page.title}</td>
                <td class="font-mono text-xs">{space.key}</td>
                <td class="text-xs text-base-content/70">
                  <.local_time at={page.absent_since} />
                </td>
                <td class="text-right">
                  <button
                    type="button"
                    phx-click="trash_page"
                    phx-value-id={page.id}
                    id={"trash-#{page.id}"}
                    class="btn btn-ghost btn-xs"
                  >
                    Move to trash
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <.list_pager
          id="absent-pager"
          path="/admin/upstream"
          page={@page}
          total={@pages_total}
          per_page={@per_page}
          params={%{"q" => @q}}
        />
      </section>
    </Layouts.app>
    """
  end

  defp load(socket) do
    %{q: q, page: page} = socket.assigns
    spaces = Mirror.absent_spaces()

    pages =
      Mirror.absent_pages(
        limit: @per_page,
        offset: Paging.offset(page, @per_page),
        query: q
      )

    last_check = ReconcileRun.last_finished()
    unfinished = ReconcileRun.unfinished()

    assign(socket,
      paused?: Settings.sync_paused?(),
      queued: nil,
      spaces: spaces,
      pages: pages,
      spaces_list: Enum.map(spaces, & &1.space),
      absent: Mirror.count_absent(),
      # What the last finished pass found, or `nil` when nobody has asked yet —
      # the difference between "nothing is missing" and "we do not know".
      last_check: last_check,
      checked_at: last_check && last_check.finished_at,
      # Two different questions, from two different places. `in_flight` asks Oban
      # whether the job is still held; `unfinished` is the pass's own cursor. A
      # killed job leaves the second without the first, and the screen must say
      # that rather than call a dead pass "running".
      in_flight: Jobs.unfinished?(ReconcileWorker),
      confirm_trash_all: nil,
      unfinished: unfinished,
      # How far the pass being watched has got, and how much there is to get
      # through — the two numbers the status sentence needs.
      progress: unfinished && ReconcileRun.summary(unfinished.run),
      spaces_count: Mirror.count_spaces(),
      # What the last finished pass compared, so "nothing is missing" comes with
      # the numbers behind it.
      summary: last_check && ReconcileRun.summary(last_check),
      pages_total: Mirror.count_absent_pages(query: q),
      per_page: @per_page
    )
  end

  # The first fact after a quiet spell is shown at once; the ones that follow
  # within the window are folded into the next redraw.
  defp refresh_now(socket) do
    socket
    |> cancel_refresh()
    |> assign(:refresh_pending?, false)
    |> load()
    |> assign(:refresh_timer, Process.send_after(self(), :refresh_cooldown, @refresh_ms))
  end

  defp cancel_refresh(%{assigns: %{refresh_timer: nil}} = socket), do: socket

  defp cancel_refresh(%{assigns: %{refresh_timer: timer}} = socket) do
    Process.cancel_timer(timer)
    assign(socket, :refresh_timer, nil)
  end

  # One sentence about what the last check compared, so the numbers cannot be read
  # apart from what they are counting.
  defp checked_sentence(last_check, summary) do
    looked_at = "#{number(last_check.spaces)} spaces"

    if summary.named > 0 do
      "#{looked_at} and #{number(summary.named)} pages, all still listed."
    else
      "#{looked_at}, all still listed."
    end
  end

  # 124149 is a number nobody reads; 124,149 is one they do.
  defp number(count) do
    count
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp plural(1, word), do: "1 #{word}"
  defp plural(count, word), do: "#{count} #{word}s"

  # One pass at a time (see `ReconcileWorker`'s uniqueness). Oban reports the
  # avoided duplicate as `conflict?: true` rather than an error, so a second
  # click while one is queued or running says so instead of saying nothing.
  defp queue_check(socket) do
    case Sync.enqueue(ReconcileWorker, %{"trigger" => "the admin screen, by #{who(socket)}"}) do
      {:ok, %{conflict?: true}} ->
        put_flash(
          socket,
          :info,
          "A check is already queued or running. This click joined it."
        )

      {:ok, job} ->
        socket
        |> assign(:queued, %{job: job, what: "A check of what the site still lists"})
        |> put_flash(:info, "Checking — it only asks Confluence what it has.")

      {:error, reason} ->
        put_flash(socket, :error, "Could not start the check: #{inspect(reason)}")
    end
  end

  defp actor(socket), do: {:user, socket.assigns.current_user}

  defp who(socket) do
    case socket.assigns.current_user do
      %{email: email} -> email
      _no_user -> "an administrator"
    end
  end
end
