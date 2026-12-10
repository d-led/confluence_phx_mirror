defmodule ConfluencePhxMirrorWeb.SitePresenceLive do
  @moduledoc """
  How many people have the mirror open, for the footer.

  Every page renders this with `live_render/3`, so Presence has a process to
  track on the controller-rendered pages as well as the LiveView ones.

  The number is not in the page the request answers. A static render is on the
  request's own path, and nothing about presence belongs there: what it costs is
  a subscription, a track and a count, all of which need a process that will
  live longer than the request. So the static render draws the shell, and the
  socket that can follow it asks for the first count once it is attached.
  """

  use ConfluencePhxMirrorWeb, :live_view

  alias ConfluencePhxMirrorWeb.LiveUserAuth
  alias ConfluencePhxMirrorWeb.Presence

  @impl true
  def mount(_params, session, socket) do
    # The page's own request already loaded the reader (`Plugs.FetchCurrentUser`)
    # and a static render hands the LiveView the conn's assigns; `assign_new` is
    # how this island asks for that copy rather than reading the account again.
    socket = assign_new(socket, :current_user, fn _ -> LiveUserAuth.reader(session) end)

    if connected?(socket) do
      topic = Presence.site_topic()
      reader_key = Presence.key(socket.assigns.current_user)

      Presence.subscribe(topic)
      {:ok, _} = Presence.track(self(), topic, Presence.site_key(reader_key), %{})

      {:ok, assign(socket, :online, Presence.online_count(reader_key))}
    else
      # Nothing about presence is on the path that renders the page: the count is
      # the socket's to answer.
      {:ok, assign(socket, :online, nil)}
    end
  end

  @impl true
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
    {:noreply, assign(socket, :online, Presence.online_count())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1" title="People with the mirror open right now">
      <.icon name="hero-users" class="size-3" />
      <span>
        Users online: <span id="site-presence-count" class="tabular-nums">{@online || "–"}</span>
      </span>
    </span>
    """
  end
end
