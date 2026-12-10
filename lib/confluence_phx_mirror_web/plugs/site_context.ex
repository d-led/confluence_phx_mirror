defmodule ConfluencePhxMirrorWeb.Plugs.SiteContext do
  @moduledoc """
  Loads the data every page needs: mirror name, spaces and last sync.

  Kept as a plug so controllers stay free of layout concerns.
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
    scope = Scope.from_assigns(conn.assigns)
    # One list, two names: the sidebar draws this window, and the switcher in the
    # top bar offers it. A screen that replaces `:spaces` with its own catalog
    # (the home page's cards, search's matches) leaves the switcher's copy alone,
    # so the menu keeps offering the shell's spaces.
    spaces = Authorization.readable_spaces(scope, limit: @switcher_limit)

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
end
