defmodule ConfluencePhxMirrorWeb.Admin.AuditExportController do
  @moduledoc """
  `GET /admin/audit/export` — the audit log as a download.

  Streamed, not assembled: the rows are read in batches and each batch is
  written to the socket before the next is read, so the export costs one batch
  of memory whatever the log's size, and a reader who closes the tab stops the
  work at the next chunk. `ConfluencePhxMirror.Audit.Export` owns the formats.

  Administrators only. The audit screen is a LiveView with an `on_mount` hook;
  this is a plain controller, so it asks the same question of the same scope
  rather than trusting the route it happens to be mounted at.
  """

  use ConfluencePhxMirrorWeb, :controller

  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Audit.Export

  @formats %{"ndjson" => :ndjson, "csv" => :csv}

  def index(conn, params) do
    if Scope.admin?(conn.assigns.current_scope) do
      download(conn, format(params))
    else
      refuse(conn)
    end
  end

  defp download(conn, format) do
    conn
    |> put_content_type(format)
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename(format)}"))
    # The log changes as the download runs, so a cached copy would be yesterday's
    # answer presented as today's.
    |> put_resp_header("cache-control", "no-store")
    |> send_chunked(200)
    |> send_rows(format)
  end

  # A client that goes away mid-download is not an error worth logging: the
  # next chunk fails, and that is the whole story.
  #
  # `write` is `chunk/2` in production and a function in a test: the adapter a
  # controller test runs on cannot stream, so this is the seam that keeps the
  # loop — one chunk a batch, a closed socket ending it — testable. Writing the
  # header is unwrapped here because it used to be the loop's *initial value*: a
  # `{:ok, conn}` tuple was then handed to `chunk/2` as a connection, which is the
  # sort of thing only an untested function gets to do.
  @doc false
  def send_rows(conn, format, write \\ &chunk/2) do
    with {:ok, conn} <- write.(conn, Export.header(format)) do
      Enum.reduce_while(Export.batches(), conn, fn events, conn ->
        case write.(conn, Export.encode(format, events)) do
          {:ok, conn} -> {:cont, conn}
          {:error, _closed} -> {:halt, conn}
        end
      end)
    end
  end

  defp refuse(conn) do
    conn
    |> put_status(:forbidden)
    |> put_resp_content_type("text/plain")
    |> send_resp(403, "The audit log is for administrators.")
  end

  defp format(%{"format" => format}) when is_binary(format) do
    Map.get(@formats, format, :ndjson)
  end

  defp format(_params), do: :ndjson

  # The header is written as a literal, one line per format: "a type read from a
  # request parameter" is what `XSS.ContentType` exists to catch, and here the
  # parameter has already been reduced to one of two atoms — so the value is
  # chosen in code rather than carried from the request.
  defp put_content_type(conn, :csv),
    do: put_resp_content_type(conn, "text/csv; charset=utf-8")

  defp put_content_type(conn, :ndjson),
    do: put_resp_content_type(conn, "application/x-ndjson; charset=utf-8")

  defp filename(format) do
    "audit-#{Date.utc_today() |> Date.to_iso8601()}.#{extension(format)}"
  end

  defp extension(:csv), do: "csv"
  defp extension(:ndjson), do: "ndjson"
end
