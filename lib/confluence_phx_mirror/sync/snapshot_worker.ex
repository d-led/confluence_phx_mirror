defmodule ConfluencePhxMirror.Sync.SnapshotWorker do
  @moduledoc """
  The scheduled pull of the whole site.

  It is *incremental* unless asked otherwise: a mirror of a big site re-reads
  only what changed upstream, because re-rendering 400k unchanged pages every
  hour buys nothing. `mode: "snapshot"` asks for a full re-read (a source that
  cannot report changes falls back to one on its own).

  Uniqueness coalesces overlapping schedules; a pull that is already queued
  makes the next tick a no-op instead of stacking work.

  What it does with the outcome is deliberately dull: a run that finishes —
  completely or, when individual pages failed, `partial` — is done, and the next
    tick picks up whatever is missing. A run that fails has already been recorded
    as failed by `Sync`, and the job is failed with the same sentence, so Oban's
    own attempt count decides whether it is tried again.

  A sync that is already in flight makes this pull wait for its turn: the gate
  belongs to one run at a time (`Sync.Gate`), and a job that answered `:ok`
  instead was a run that never happened — the row read "completed", the screen
  said nothing, and not one request had been made. That is what an operator's
  press saw while a sweep was still reading the site one space at a time. A
  verify pass holding the lock is the same wait, a minute at a time.
  """

  use Oban.Worker,
    queue: :sync,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :queue], states: :incomplete]

  require Logger

  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SpaceScope

  @default_trigger "the sync schedule"
  @actor {:system, "snapshot-worker"}

  @impl true
  def perform(%Oban.Job{id: job_id, args: args}) do
    with :ok <- accept() do
      case Sync.run(
             mode(args),
             [job_id: job_id, actor: @actor, trigger: trigger(args)] ++ identities(args)
           ) do
        {:ok, _run} ->
          :ok

        {:error, :paused} ->
          # Nothing is read from the site while the pause is on; the job keeps its
          # place in the queue and comes back after the operator resumes.
          Sync.paused_wait()

        {:error, :already_running} ->
          # A wait, not a `:ok`: reporting success for a run that never started is
          # the one thing this worker must not do. Oban snoozes without spending an
          # attempt, and the pull runs as soon as the gate is free — whoever asked
          # for it, the schedule or a person.
          Logger.info("a sync is already running; this pull waits for its turn")
          {:snooze, 60}

        {:error, message} ->
          {:error, message}
      end
    end
  end

  # A deployment that names no spaces mirrors the whole site, which is the right
  # default for a server given one site to mirror. The tool is not that: somebody
  # opened it to keep *their* spaces, and "everything" is a run nobody asked for —
  # against a real site, at its rate limit. So an unscoped run is cancelled with a
  # reason rather than started, and the reason is what `/admin/jobs` shows.
  #
  # Refusing is the only safe answer here: the other way of meaning "nothing" is an
  # empty list, and the sync reads an empty whitelist as "everything outside it",
  # which trashes it.
  defp accept do
    case SpaceScope.refusal() do
      :ok ->
        :ok

      {:error, :no_spaces_chosen} ->
        Logger.warning(
          "sync cancelled: this tool has no spaces chosen, and a tool never mirrors " <>
            "the whole site by itself. Choose one on the Desktop screen."
        )

        {:cancel, "no spaces chosen"}
    end
  end

  defp mode(%{"mode" => "snapshot"}), do: :snapshot
  defp mode(_args), do: :incremental

  # A pull asked for the content only: what the site says changed, with nothing
  # read about the people who wrote it. It is how a big site is caught up
  # without spending the run on group membership; an ordinary pull settles the
  # people afterwards.
  defp identities(%{"identities" => "skip"}), do: [identities: :skip]
  defp identities(_args), do: []

  defp trigger(%{"trigger" => trigger}) when is_binary(trigger) and trigger != "",
    do: trigger

  defp trigger(_args), do: @default_trigger
end
