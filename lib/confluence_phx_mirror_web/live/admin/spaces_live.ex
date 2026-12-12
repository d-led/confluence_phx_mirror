defmodule ConfluencePhxMirrorWeb.Admin.SpacesLive do
  @moduledoc """
  Which spaces this mirror imports, and which ones it could.

  Two lists decide it, and they add up: the keys the deployment fixes
  (`CM_SPACES`) and the ones added here. What is on offer comes from
  Confluence's own listing, held in memory for a few minutes (`SpaceDirectory`),
  so the screen is not one request per render.

  A mirror that imports *every* space has nothing to add — everything is
  already in — so the page says that instead of offering a list. Narrowing such
  a mirror is a decision about what to stop importing, and it starts with
  `CM_SPACES`, not with a button here.
  """

  use ConfluencePhxMirrorWeb, :live_view

  import ConfluencePhxMirrorWeb.UIComponents
  import ConfluencePhxMirrorWeb.AdminComponents

  alias ConfluencePhxMirror.{Mirror, Settings, SpaceDirectory, Trash}
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.{SpaceScope, SpaceWorker}
  alias ConfluencePhxMirrorWeb.Admin.{Paging, SettingsRefusal}
  alias ConfluencePhxMirrorWeb.Time

  # A mirror can hold hundreds of spaces, so the list is a page of them with a
  # filter over all of them — never the newest handful and a note.
  @per_page 25

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "Spaces", q: "", page: 1, confirm: nil) |> load()}
  end

  # Which page and which filter are the address, so a colleague can be sent the
  # question instead of the screen it was asked on.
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

  # The list's own events and the sync's are two areas of the screen, and each
  # lives in its own function: a clause written inside this one is counted
  # against it, and every condition inside a clause with it.
  @listing_events ~w(filter add remove suggest pick_space)
  @syncing_events ~w(sync ask_sync_forced dismiss_confirm sync_forced)

  @impl true
  def handle_event(event, params, socket) when event in @listing_events,
    do: listing(event, params, socket)

  def handle_event(event, params, socket) when event in @syncing_events,
    do: syncing(event, params, socket)

  # One line, because the decision it makes is the site's and not this screen's.
  def handle_event("refresh", _params, socket), do: refresh_the_site(socket)

  defp listing("filter", %{"q" => q}, socket) do
    # The filter is typed into, not navigated to: a patch per keystroke that
    # pushed would put every keystroke on the back button.
    {:noreply, push_patch(socket, to: ~p"/admin/spaces?#{[q: q, page: 1]}", replace: true)}
  end

  defp listing("add", params, socket), do: add_space(socket, params["key"] || "")

  defp listing("remove", %{"key" => key}, socket) do
    # Removing a space is a decision about the mirror, not only about the next
    # run: what is already here goes to the trash, where the holding period and
    # the trash screen still apply. Without that, narrowing the set left content
    # nobody was configured to keep and no way to say so.
    case Trash.forget(actor(socket), key) do
      {:ok, %{pages: pages}} -> change(socket, {:ok, :removed}, removed_message(key, pages))
      {:error, reason} -> change(socket, {:error, reason}, "")
    end
  end

  # Typing narrows what the site lists; picking one adds it. The list comes from
  # `SpaceDirectory`, so a keystroke costs no request to Confluence.
  defp listing("suggest", %{"key" => typed}, socket) do
    {:noreply, assign(socket, add_key: typed, space_suggestions: suggestions(typed))}
  end

  defp listing("pick_space", %{"key" => key}, socket), do: pick_space(socket, key)

  defp add_space(socket, key) do
    if SpaceScope.wanted() == :all do
      {:noreply, put_flash(socket, :error, narrowing_refusal())}
    else
      change(socket, SpaceScope.add(key, actor(socket)), added_message(key))
    end
  end

  defp pick_space(socket, key) do
    if SpaceScope.wanted() == :all do
      {:noreply, put_flash(socket, :error, narrowing_refusal())}
    else
      socket
      |> assign(:add_key, "")
      |> push_event("space_key_value", %{value: ""})
      |> change(SpaceScope.add(key, actor(socket)), added_message(key))
    end
  end

  # A row's own refresh: the job the overview's "Sync one space" queues, reached
  # from the list an administrator is already reading rather than through a find
  # box that has to be told which space they mean.
  defp syncing("sync", params, socket), do: refresh_space(params, socket)

  # The caret beside it: every page of this space, changed or not. The job s
  # says so in its arguments, which is what makes the run re-read a page whose
  # version stood still — and it is behind a caret with its cost on the confirm,
  # because it spends a request per page.
  defp syncing("ask_sync_forced", params, socket), do: ask_to_reread(params, socket)

  defp syncing("dismiss_confirm", _params, socket),
    do: {:noreply, assign(socket, :confirm, nil)}

  defp syncing("sync_forced", params, socket), do: reread_everything(params, socket)

  defp refresh_space(%{"key" => key}, socket) do
    case Sync.enqueue(SpaceWorker, %{"space_key" => key, "trigger" => requested_by(socket)}) do
      {:ok, _job} ->
        {:noreply, put_flash(socket, :info, "A refresh of #{key} is queued.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not queue a refresh of #{key}: #{inspect(reason)}")}
    end
  end

  defp ask_to_reread(%{"key" => key}, socket) do
    {:noreply,
     assign(socket, :confirm, %{
       title: "Read every page of #{key} again, changed or not?",
       label: "Re-read every page",
       event: "sync_forced",
       params: %{"key" => key}
     })}
  end

  defp reread_everything(%{"key" => key}, socket) do
    args = %{
      "space_key" => key,
      "force" => true,
      "trigger" => "#{requested_by(socket)}, re-reading every page of #{key}"
    }

    socket = assign(socket, :confirm, nil)

    case Sync.enqueue(SpaceWorker, args) do
      {:ok, _job} ->
        {:noreply, put_flash(socket, :info, "A full re-read of #{key} is queued.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not queue a re-read of #{key}: #{inspect(reason)}")}
    end
  end

  defp refresh_the_site(socket) do
    if socket.assigns.paused? do
      {:noreply, put_flash(socket, :error, suspended_message())}
    else
      case SpaceDirectory.refresh() do
        {:ok, _spaces} ->
          {:noreply, socket |> load() |> put_flash(:info, "Confluence was asked again.")}

        {:error, :paused} ->
          {:noreply, put_flash(socket, :error, suspended_message())}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Confluence did not answer: #{inspect(reason)}")}
      end
    end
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
      page_title="Spaces"
      sidebar?={false}
    >
      <:subnav>
        <.admin_nav current={:spaces} />
      </:subnav>

      <.admin_header
        title="Spaces"
        subtitle="What this mirror imports, and what it could import next."
      >
        <:actions>
          <button
            type="button"
            phx-click="refresh"
            id="refresh-spaces"
            class="btn btn-outline btn-sm"
            disabled={@paused?}
            title={if @paused?, do: "Confluence calls are paused — resume in Settings"}
          >
            Check Confluence
          </button>
        </:actions>
      </.admin_header>

      <section class="mt-5 rounded-xl border border-base-300/70 bg-base-100 p-4">
        <h2 class="text-[11px] font-semibold uppercase tracking-[0.14em] text-base-content/70">
          Imported
        </h2>

        <p :if={@wanted == :all} id="every-space" class="mt-2 max-w-2xl text-xs text-base-content/70">
          Every space the site lists. Nothing has narrowed this mirror, so there is nothing to add
          here — narrowing starts with <code class="font-mono">CM_SPACES</code>, and the keys named
          there can be widened on this page or at <code class="font-mono">/admin/settings</code>.
        </p>

        <div :if={@wanted != :all} class="mt-2 space-y-2">
          <ul id="space-whitelist" class="flex flex-wrap gap-1.5">
            <li :for={key <- @fixed} class="badge badge-ghost gap-1.5 font-mono text-xs">
              {key}
              <span class="text-[10px] font-sans uppercase tracking-wide text-base-content/70">
                CM_SPACES
              </span>
            </li>
            <li
              :for={key <- @added}
              id={"whitelist-#{key}"}
              class="badge badge-primary gap-1.5 font-mono text-xs"
            >
              {key}
              <button
                type="button"
                phx-click="remove"
                phx-value-key={key}
                aria-label={"Stop importing #{key}"}
                class="text-[10px] font-sans uppercase tracking-wide hover:underline"
              >
                Remove
              </button>
            </li>
          </ul>
        </div>
      </section>

      <section class="mt-4 rounded-xl border border-base-300/70 bg-base-100 p-4">
        <h2 class="text-[11px] font-semibold uppercase tracking-[0.14em] text-base-content/70">
          Mirrored
        </h2>

        <.list_filter
          id="mirrored-filter"
          value={@q_text}
          label="Filter the mirrored spaces by name or key"
          placeholder="Name or key"
        />

        <p :if={@mirrored == [] and @q != ""} id="no-mirrored-match" class="mt-2 text-xs">
          No space here matches “{@q}”. The filter covers every mirrored space, not this page.
        </p>

        <p :if={@mirrored == [] and @q == ""} class="mt-2 text-xs text-base-content/70">
          Nothing is mirrored yet — the first sync decides what arrives.
        </p>

        <table :if={@mirrored != []} class="mt-2 w-full text-xs">
          <thead class="text-left text-base-content/70">
            <tr>
              <th class="py-1 pr-3 font-medium">Space</th>
              <th class="py-1 pr-3 font-medium">Key</th>
              <th class="py-1 pr-3 text-right font-medium">Pages</th>
              <th class="py-1 text-right font-medium">Last read</th>
              <th class="py-1 text-right font-medium"><span class="sr-only">Refresh</span></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{key, name, synced_at, pages} <- @mirrored} class="border-t border-base-300/50">
              <td class="py-1.5 pr-3">
                <.link href={~p"/spaces/#{key}"} class="link">{name}</.link>
              </td>
              <td class="py-1.5 pr-3 font-mono text-[11px]">{key}</td>
              <td class="py-1.5 pr-3 text-right tabular-nums">{pages}</td>
              <td class="py-1.5 pr-3 text-right text-base-content/70">{Time.ago(synced_at)}</td>
              <td class="py-1.5 text-right">
                <div class="join">
                  <button
                    type="button"
                    id={"sync-space-#{key}"}
                    phx-click="sync"
                    phx-value-key={key}
                    class="btn btn-ghost btn-xs join-item gap-1"
                    title={"Read #{key} from Confluence again, what changed"}
                  >
                    <.icon name="hero-arrow-path" class="size-3.5" /> Sync
                  </button>
                  <.more_menu
                    id={"sync-space-more-#{key}"}
                    align={:end}
                    label={"More ways to read #{key}"}
                    note="Every page again: minutes on a small space, hours on a large one."
                    caret_class="btn btn-ghost btn-xs join-item border-l border-base-content/10"
                  >
                    <button
                      type="button"
                      id={"resync-space-#{key}"}
                      phx-click="ask_sync_forced"
                      phx-value-key={key}
                      phx-disable-with="Queueing…"
                      class="flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left text-sm whitespace-normal transition hover:bg-base-200"
                    >
                      <.icon name="hero-arrow-path-rounded-square" class="mt-0.5 size-4 shrink-0" />
                      Re-read every page
                    </button>
                  </.more_menu>
                </div>
              </td>
            </tr>
          </tbody>
        </table>

        <.list_pager
          id="mirrored-pager"
          path="/admin/spaces"
          page={@page}
          total={@mirrored_total}
          per_page={@per_page}
          params={%{"q" => @q}}
        />
      </section>

      <section :if={@wanted != :all} class="mt-4 rounded-xl border border-base-300/70 bg-base-100 p-4">
        <h2 class="text-[11px] font-semibold uppercase tracking-[0.14em] text-base-content/70">
          Add a space
        </h2>

        <p :if={@offers == {:error, :paused}} class="mt-2 text-xs">
          Confluence calls are paused, so there is no list to choose from — the keys below are what
          was added before the pause. <a href={~p"/admin/settings"} class="link">Resume in Settings</a>.
        </p>

        <p :if={@offers == {:error, :unreachable}} class="mt-2 text-xs text-base-content/70">
          Confluence did not answer, so there is no list to choose from. <em>Check Confluence</em>
          tries again.
        </p>

        <p :if={@offers == {:ok, []}} id="nothing-to-add" class="mt-2 text-xs text-base-content/70">
          Every space the site lists is already imported. Personal spaces are never offered.
        </p>

        <form
          :if={match?({:ok, [_ | _]}, @offers)}
          id="add-space"
          phx-submit="add"
          class="mt-3 flex flex-wrap items-end gap-2"
        >
          <label class="block text-xs" for="add-space-key">Space</label>
          <.space_key_input
            id="add-space-key"
            name="key"
            value={@add_key}
            change="suggest"
            class="input input-sm w-56 font-mono"
          />
          <button type="submit" id="add-space-submit" class="btn btn-primary btn-sm">
            Add
          </button>
        </form>

        <div :if={match?({:ok, [_ | _]}, @offers)} class="max-w-md">
          <.space_suggestions
            id="add-space-suggestions"
            suggestions={@space_suggestions}
            label="Spaces to add"
          />
        </div>

        <p :if={match?({:ok, [_ | _]}, @offers)} class="mt-2 max-w-2xl text-xs text-base-content/70">
          A key or a name narrows the site's own listing — every space it has is on offer, and
          personal spaces never are. Adding a key widens the list; the next run imports it, and
          nothing is removed that way.
        </p>
      </section>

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

  defp change(socket, result, message) do
    case result do
      {:ok, _applied} ->
        {:noreply, socket |> load() |> put_flash(:info, message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, SettingsRefusal.message(reason))}
    end
  end

  defp load(socket) do
    %{q: q, page: page} = socket.assigns

    assign(socket,
      paused?: Settings.sync_paused?(),
      wanted: SpaceScope.wanted(),
      fixed: SpaceScope.fixed(),
      added: SpaceScope.added(),
      per_page: @per_page,
      mirrored:
        Mirror.spaces_by_last_sync(@per_page,
          query: q,
          offset: Paging.offset(page, @per_page)
        ),
      mirrored_total: Mirror.count_mirrored_spaces(query: q),
      offers: offers(),
      add_key: socket.assigns[:add_key] || "",
      space_suggestions: socket.assigns[:space_suggestions] || []
    )
  end

  # What to type ahead of: the site's own listing, cached, minus whatever is
  # already imported and minus personal spaces. A site that does not answer has
  # nothing to offer, which is the same screen as "nothing left to add".
  defp suggestions(typed) do
    case SpaceDirectory.suggest(typed, excluding: SpaceScope.fixed() ++ SpaceScope.added()) do
      {:ok, spaces} -> spaces
      {:error, _unreachable} -> []
    end
  end

  defp narrowing_refusal do
    "This mirror imports every space, so naming one would narrow it to the keys you name. Set CM_SPACES first."
  end

  defp suspended_message do
    "Confluence calls are paused, so nothing was asked. Resume the sync in Settings."
  end

  # Only what is not already imported is worth offering: a mirror that takes
  # everything has nothing left, and a personal space is never what an operator
  # means to publish.
  defp offers do
    case SpaceDirectory.available() do
      {:ok, spaces} ->
        offered =
          spaces
          |> Enum.reject(&(&1[:type] == "personal" or SpaceScope.import?(&1.key)))
          |> Enum.sort_by(&{&1[:name], &1.key})

        {:ok, offered}

      {:error, :paused} ->
        {:error, :paused}

      {:error, _reason} ->
        {:error, :unreachable}
    end
  end

  defp added_message(key) do
    case SpaceScope.wanted() do
      :all ->
        "#{key} added."

      keys ->
        "#{key} added. The next run imports #{Enum.join(keys, ", ")}; anything else is trashed."
    end
  end

  defp removed_message(key, 0), do: "#{key} removed — nothing of it was mirrored."

  defp removed_message(key, pages),
    do: "#{key} removed — #{pages} page(s) moved to the trash."

  defp actor(socket), do: {:user, socket.assigns.current_user}

  # Every run's log answers "who asked for this?", so a manual one carries the
  # address of the administrator who pressed the button.
  defp requested_by(socket) do
    case socket.assigns[:current_user] do
      nil -> "the spaces screen"
      user -> "the spaces screen, by #{user.email}"
    end
  end
end
