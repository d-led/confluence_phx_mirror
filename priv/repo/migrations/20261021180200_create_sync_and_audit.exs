defmodule ConfluencePhxMirror.Repo.Migrations.CreateSyncAndAudit do
  @moduledoc """
  Audit trail of the mirror: every sync run, every webhook delivery and every
  content / account mutation is recorded here.
  """
  use Ecto.Migration

  def change do
    # A run's row exists before its work does — `started_at` is required and
    # `finished_at` is not — so a node that dies mid-run leaves the row that
    # says so instead of no record at all. The counters live in one `stats` map
    # because the set of them grows with every phase and nothing queries them by
    # name; the dashboard reads the map whole.
    create table(:sync_runs) do
      add :source, :string, null: false
      add :mode, :string, null: false
      add :status, :string, null: false, default: "running"
      add :started_at, :utc_datetime, null: false
      add :finished_at, :utc_datetime
      add :stats, :map, null: false, default: %{}
      add :error, :text
      timestamps(type: :utc_datetime)
    end

    create index(:sync_runs, [:started_at])
    # "what is running now" is asked before every other question in the admin
    # screens, and it is a scan without this.
    create index(:sync_runs, [:status])

    # An audit row is written once and never updated, which is why there is no
    # `updated_at` and why `inserted_at` is spelled out rather than taken from
    # `timestamps/1`. `actor_label` is a copy of the name at the time: the
    # account may be deleted later, and the trail must still read.
    create table(:audit_events) do
      add :actor_type, :string, null: false
      add :actor_id, :string
      add :actor_label, :string
      add :action, :string, null: false
      add :entity_type, :string
      add :entity_id, :string
      add :metadata, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime, null: false
    end

    create index(:audit_events, [:inserted_at])
    create index(:audit_events, [:action])
    # "what happened to this page" — the one filter an administrator uses on the
    # trail besides the date.
    create index(:audit_events, [:entity_type, :entity_id])

    # A delivery is evidence, not a queue: the payload is kept exactly as the
    # site sent it, and `signature_valid` defaults to false so an unverified
    # delivery can never be mistaken for a verified one.
    create table(:webhook_deliveries) do
      add :event_type, :string
      add :payload, :map, null: false, default: %{}
      add :signature_valid, :boolean, null: false, default: false
      add :status, :string, null: false, default: "received"
      add :error, :text
      add :received_at, :utc_datetime, null: false
      add :processed_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create index(:webhook_deliveries, [:received_at])
    create index(:webhook_deliveries, [:status])
  end
end
