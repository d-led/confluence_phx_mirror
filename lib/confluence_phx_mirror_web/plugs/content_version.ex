defmodule ConfluencePhxMirrorWeb.Plugs.ContentVersion do
  @moduledoc """
  Reads the content version once for the request, so every total it asks for is
  kept or repaired against the same answer.

  `Mirror.Counters` keys its cache on a version — the newest page, the newest
  write, the live spaces, the newest permission, the newest run — and each
  `fetch/2` reads it. A page asks more than once (what every reader sees, then
  the page's own bundle), and each read is a round trip. One per request answers
  all of them, and the reading is dropped before the response leaves, so no
  later request inherits it.
  """

  import Plug.Conn

  alias ConfluencePhxMirror.Mirror.Counters

  def init(opts), do: opts

  def call(conn, _opts) do
    Counters.begin_request()

    register_before_send(conn, fn conn ->
      Counters.end_request()
      conn
    end)
  end
end
