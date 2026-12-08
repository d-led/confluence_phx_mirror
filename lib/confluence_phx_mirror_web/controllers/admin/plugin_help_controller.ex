defmodule ConfluencePhxMirrorWeb.Admin.PluginHelpController do
  @moduledoc """
  `GET /admin/plugins/help.json` — what a plugin script may do, as data.

  The screen at `/admin/plugins` answers this for a person reading it. This
  answers it for anything that has to *ask*: the desktop build's own window, a
  script that generates a plugin's skeleton, an editor that wants to offer the
  allowlist while somebody types. There is one source for both — the screen and
  this endpoint read `ConfluencePhxMirror.Plugins.Playground.help/0`, which reads
  the allowlist the sandbox actually enforces.

  Administrators only, like every other `/admin` route: the playground shows what
  a deployment's folder holds, and this is its table of contents.

  `?q=` filters the function list, the same way the screen's search does; without
  it the list is empty, because every function in the allowlist is a wall rather
  than an answer.
  """

  use ConfluencePhxMirrorWeb, :controller

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Plugins.Playground

  def show(conn, params) do
    if Scope.admin?(conn.assigns.current_scope) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(payload(Playground.help(), Playground.functions(params["q"] || "")))
    else
      conn
      |> send_resp(403, "administrators only")
      |> halt()
    end
  end

  # String keys throughout, and the shape fixed whatever the query was: a client
  # reads this without learning our atoms.
  defp payload(help, functions) do
    %{
      "hooks" =>
        Enum.map(help.hooks, fn hook ->
          %{"name" => hook.name, "in_scope" => hook.in_scope, "answer" => hook.answer}
        end),
      "allowed_modules" => help.allowed,
      "refused_modules" => help.refused,
      "page_facts" => help.facts,
      "budgets" => %{
        "timeout_ms" => help.budgets.timeout_ms,
        "max_length" => help.budgets.max_length,
        "max_reductions" => help.budgets.max_reductions
      },
      "plugins_fingerprint" => help.fingerprint,
      "scripts" => help.scripts,
      "functions" => functions
    }
  end
end
