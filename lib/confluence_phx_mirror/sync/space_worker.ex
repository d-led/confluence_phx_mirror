defmodule ConfluencePhxMirror.Sync.SpaceWorker do
  @moduledoc """
  Refreshes one space (used by the admin UI and webhooks).

  The outcome is left to `Sync.run/2`, which records the run — finished,
  stopped, or failed — and answers with it. A failed run is handed back to Oban
  as `{:error, message}`, so the attempt count and the backoff are Oban's own and
  the jobs page shows the sentence the run's row already carries.

  A sync already in flight makes this job wait rather than drop the refresh.

  `"force"` in the job args is a person saying "now": it is what an
  administrator's resync of a space carries, and it re-reads every page the
  space lists, including the ones whose version did not move.
  """

  use Oban.Worker,
    queue: :sync,
    max_attempts: 3,
    unique: [period: 120, keys: [:space_key], states: :incomplete]

  alias ConfluencePhxMirror.Sync

  @default_trigger "a webhook"
  @actor {:system, "space-worker"}

  @impl true
  def perform(%Oban.Job{id: job_id, args: %{"space_key" => space_key} = args}) do
    case Sync.run(
           :space,
           [
             space_key: space_key,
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

  defp trigger(%{"trigger" => trigger}) when is_binary(trigger) and trigger != "",
    do: trigger

  defp trigger(_args), do: @default_trigger

  defp force?(%{"force" => true}), do: true
  defp force?(_args), do: false

  # A press asked for the content only: the space's pages and files, with
  # nothing read about the people who wrote them.
  defp identities(%{"identities" => "skip"}), do: [identities: :skip]
  defp identities(_args), do: []
end
