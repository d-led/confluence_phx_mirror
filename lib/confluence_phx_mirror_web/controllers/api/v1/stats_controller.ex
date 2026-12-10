defmodule ConfluencePhxMirrorWeb.Api.V1.StatsController do
  @moduledoc "Mirror statistics and freshness."

  use ConfluencePhxMirrorWeb, :controller

  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirrorWeb.Time

  def show(conn, _params) do
    last_sync = Sync.last_successful_run()
    stats = Mirror.stats()

    json(conn, %{
      "stats" => stats,
      "lastSync" =>
        last_sync &&
          %{
            "id" => last_sync.id,
            "mode" => last_sync.mode,
            "status" => last_sync.status,
            "startedAt" => Time.iso(last_sync.started_at),
            "finishedAt" => Time.iso(last_sync.finished_at),
            "stats" => last_sync.stats
          },
      "source" => %{
        "reader" => Source.source() |> Module.split() |> List.last(),
        "kind" => Source.kind(Source.source())
      }
    })
  end
end
