defmodule ConfluencePhxMirrorWeb.Plugs.SiteContext do
  @moduledoc """
  Loads the data every page needs: mirror name, spaces and last sync.

  The space window is the exception, because it is not what a page is *about*.
  A screen that shows a space draws that space's tree in the sidebar, and the
  only other reader of the shell's list is the top bar's switcher — a menu, whose
  contents are asked for when it opens. So those screens leave the window to the
  switcher's own socket (`SpaceSwitcherLive`), and the request reads nothing for
  the shell's navigation. A screen with no space draws the list itself, and gets
  it here.
  """

  import Plug.Conn

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Authorization
  alias ConfluencePhxMirror.Sites
  alias ConfluencePhxMirror.SiteSettings
  alias ConfluencePhxMirror.Sync

  # The switcher is a menu. A mirror with a thousand spaces lists a window of
  # them and links to the directory, rather than sending a thousand rows with
  # every page a reader opens.
  @switcher_limit 25

  def init(opts), do: opts

  @doc "How many spaces the shell's switcher lists."
  def switcher_limit, do: @switcher_limit

  def call(conn, _opts) do
    # One list, two names: the sidebar draws this window on the screens that have
    # no space to show, and the switcher in the top bar offers it. A screen that
    # replaces `:spaces` with its own catalog (the home page's cards, search's
    # matches) leaves the switcher's copy alone, so the menu keeps offering the
    # shell's spaces.
    spaces = if shows_a_space?(conn), do: [], else: space_window(conn)

    conn
    |> assign(:mirror_name, Sites.name())
    |> assign(:mirror_url, Sites.url())
    |> assign(:mirror_host, Sites.host())
    |> assign(:site_lang, SiteSettings.lang())
    |> assign(:spaces, spaces)
    |> assign(:switcher_spaces, spaces)
    |> assign(:last_sync_run, Sync.last_successful_run())
    |> assign(:mirror_source, ConfluencePhxMirror.Confluence.Source.source())
  end

  defp space_window(conn) do
    conn.assigns |> Scope.from_assigns() |> Authorization.readable_spaces(limit: @switcher_limit)
  end

  # `/spaces/<key>` and everything below it is a screen about one space: its own
  # tree is the sidebar. `/spaces` alone is the directory, which lists them.
  defp shows_a_space?(%Plug.Conn{path_info: ["spaces", key | _rest]}), do: key != ""
  defp shows_a_space?(%Plug.Conn{}), do: false
end
