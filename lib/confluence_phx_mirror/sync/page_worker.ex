defmodule ConfluencePhxMirror.Sync.PageWorker do
  @moduledoc """
  Pulls one page, typically triggered by a webhook.

  Jobs for the same page within a minute are coalesced (`unique`), because
  Confluence often sends several events for one edit.

  The outcome is left to `Sync.run/2`, which records the run — finished,
  stopped, or failed — and answers with it. A failed run is handed back to Oban
  as `{:error, message}`, so the attempt count and the backoff are Oban's own and
  the jobs page shows the sentence the run's row already carries.

  A sync already in flight makes this job wait rather than drop the edit: the
  webhook said a page changed, and snoozing keeps that promise.

  `"force"` in the job args is a person saying "now": it is what an
  administrator's resync carries, and it is the one way past the floor a live
  doc's copy gets (see `Sync.live_doc_fresh?/1`).
  """

  use Oban.Worker,
    queue: :sync,
    max_attempts: 5,
    unique: [period: 60, keys: [:confluence_id], states: :incomplete]

  alias ConfluencePhxMirror.Sync

  @default_trigger "a webhook"
  @actor {:system, "page-worker"}

  @impl true
  def perform(%Oban.Job{id: job_id, args: %{"confluence_id" => id} = args}) do
    case Sync.run(
           :page,
           [
             confluence_id: confluence_id(id),
             job_id: job_id,
             actor: @actor,
             trigger: trigger(args),
             force: force?(args)
           ] ++ identities(args)
         ) do
      {:ok, _run} ->
        :ok

      {:error, :paused} ->
        Sync.paused_wait()

      {:error, :already_running} ->
        Sync.wait_or_stand_down()

      {:error, message} ->
        {:error, message}
    end
  end

  # Job arguments survive a round trip through JSON, so an id may come back as
  # the number it was queued as or as the string a webhook payload carried.
  defp confluence_id(id) when is_integer(id), do: id
  defp confluence_id(id), do: String.to_integer(id)

  defp trigger(%{"trigger" => trigger}) when is_binary(trigger) and trigger != "",
    do: trigger

  defp trigger(_args), do: @default_trigger

  defp force?(%{"force" => true}), do: true
  defp force?(_args), do: false

  # A press asked for the content only: the page and its files, with nothing
  # read about the people who wrote it.
  defp identities(%{"identities" => "skip"}), do: [identities: :skip]
  defp identities(_args), do: []
end
