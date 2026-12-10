defmodule ConfluencePhxMirrorWeb.PagePresenceLive do
  @moduledoc """
  Who is reading this page, for its rail — and, where the rail is hidden, how
  many.

  A page is a controller response and has no process of its own, so
  `live_render/3` gives Presence one to track: the reader is on the page while
  this LiveView is alive, and gone when the tab closes.

  The rail is the wide layout's widget and owns the tracking. The page's
  metadata row renders the same LiveView with `"presence_variant" => "compact"`,
  which shows an icon and the count on the screens the rail is hidden on. It
  subscribes but does not track: a second process tracking the same page would
  count an anonymous reader twice, since nothing but their connection tells
  one anonymous reader from another.
  """

  use ConfluencePhxMirrorWeb, :live_view

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Authorization
  alias ConfluencePhxMirrorWeb.LiveUserAuth
  alias ConfluencePhxMirrorWeb.Presence

  @impl true
  def mount(_params, session, socket) do
    # The page's request already loaded the reader and built its scope, and a
    # static render hands the LiveView the conn's assigns: `assign_new` is how
    # this island asks for those copies instead of reading them again.
    socket = assign_new(socket, :current_user, fn _ -> LiveUserAuth.reader(session) end)

    socket =
      assign_new(socket, :current_scope, fn _ -> Scope.for_user(socket.assigns.current_user) end)

    reader = socket.assigns.current_user
    socket = assign(socket, :compact?, session["presence_variant"] == "compact")

    case readable_page_id(session["presence_page"], socket.assigns.current_scope) do
      {:ok, page_id} ->
        {:ok, watching(socket, Presence.topic(page_id), reader)}

      :error ->
        # A page the reader cannot open is not found anywhere else either, so
        # nobody is listed: Presence names who is reading.
        {:ok, assign(socket, :readers, [])}
    end
  end

  defp watching(socket, topic, reader) do
    key = Presence.key(reader)

    if connected?(socket) do
      Presence.subscribe(topic)
      unless socket.assigns.compact?, do: track(topic, key, reader)
    end

    assign(socket, :readers, Presence.readers(topic, {key, Presence.name(reader)}))
  end

  defp track(topic, key, reader) do
    {:ok, _} = Presence.track(self(), topic, key, %{user: Presence.name(reader)})
    :ok
  end

  # Both shapes of this widget — the rail and the count on a narrow screen — are
  # rendered into every page view, so the mount is on the page's own critical
  # path. It needs the page's identity and one answer about it, not the row: the
  # id in the session is the topic, and the permission rule says whether anybody
  # may be listed under it.
  defp readable_page_id(confluence_id, scope) do
    with {id, ""} <- Integer.parse(to_string(confluence_id)),
         true <- Authorization.can_read_page?(scope, id) do
      {:ok, id}
    else
      _ -> :error
    end
  end

  @impl true
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff", topic: topic}, socket) do
    {:noreply, assign(socket, :readers, Presence.readers(topic))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <span
      :if={@compact?}
      id="page-presence-compact"
      class="inline-flex items-center gap-1 xl:hidden"
      title="Reading now"
    >
      <.icon name="hero-users" class="size-3.5" />
      <span id="page-presence-compact-count" class="tabular-nums">{length(@readers)}</span>
    </span>

    <div :if={not @compact?}>
      <p class="flex items-baseline gap-1.5">
        <span id="page-presence-count" class="text-2xl font-semibold tabular-nums">
          {length(@readers)}
        </span>
        <span class="text-xs text-base-content/70">reading this page</span>
      </p>
      <ul id="page-presence-readers" class="mt-2 space-y-1 text-xs text-base-content/70">
        <li :for={name <- @readers} class="truncate">{name}</li>
      </ul>
    </div>
    """
  end
end
