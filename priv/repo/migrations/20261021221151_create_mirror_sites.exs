defmodule ConfluencePhxMirror.Repo.Migrations.CreateMirrorSites do
  @moduledoc """
  Which site this database belongs to, in one row.

  A mirror is written by exactly one site, and the guard (`Sites.Guard`) refuses
  to sync a database that was filled from another one. That fact has to live in
  the database rather than in an environment variable, because the variable can
  be changed under a database that is already full of somebody else's pages.

  The table has no generated id — the row is `id: 1` and the schema says so with
  `@primary_key {:id, :integer, autogenerate: false}` — so a second site cannot
  be inserted beside the first; `key` is unique for the same reason, and both
  constraints are what make "there is one site" true rather than intended.
  """
  use Ecto.Migration

  def change do
    create table(:mirror_sites, primary_key: false) do
      add :id, :integer, primary_key: true
      # The configuration key the site is identified by (`CM_SITE`-style), and
      # `base_url`/`source`/`kind` are what the guard compares a booting
      # deployment against.
      add :key, :string, null: false
      add :base_url, :string
      add :source, :string
      add :kind, :string, null: false, default: "demo"

      timestamps(type: :utc_datetime)
    end

    create unique_index(:mirror_sites, [:key])
  end
end
