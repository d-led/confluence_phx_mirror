defmodule ConfluencePhxMirror.Repo.Migrations.CreatePermissions do
  @moduledoc """
  Access as the site stated it, for spaces and for single pages.

  Nothing here is the mirror's own opinion: a row is one answer Confluence gave
  ("this group may read this space"), copied in during a sync so that a reader's
  access can be decided with the site unreachable. `subject_type` and
  `subject_key` are the site's own spelling — `user` and an account id, `group`
  and a name — because a name is what an administrator recognises and an account
  id is what a session carries.

  The unique index on the four columns is the point of the table: a limitation
  listed twice is one grant, so writing a page's restrictions again replaces
  rather than accumulates.
  """
  use Ecto.Migration

  def change do
    create table(:space_permissions) do
      add :space_id, references(:spaces, on_delete: :delete_all), null: false
      add :operation, :string, null: false, default: "read"
      add :subject_type, :string, null: false
      add :subject_key, :string

      timestamps(type: :utc_datetime)
    end

    create index(:space_permissions, [:space_id, :operation])

    create unique_index(
             :space_permissions,
             [:space_id, :operation, :subject_type, :subject_key],
             name: :space_permissions_unique
           )

    # The page-level restrictions a page carries on top of its space's. Separate
    # from `space_permissions` because they are answered at different times: the
    # space decides whether a reader may see the space at all, the page decides
    # the exception.
    create table(:page_restrictions) do
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :operation, :string, null: false, default: "read"
      add :subject_type, :string, null: false
      add :subject_key, :string

      timestamps(type: :utc_datetime)
    end

    create index(:page_restrictions, [:page_id, :operation])

    create unique_index(
             :page_restrictions,
             [:page_id, :operation, :subject_type, :subject_key],
             name: :page_restrictions_unique
           )

    alter table(:users) do
      # The bridge between a mirror account and Confluence: restrictions name
      # accounts and groups, so a reader needs the same identifiers here.
      add :confluence_account_id, :string

      # The groups the last sync saw this account in, denormalised for the same
      # reason `pages.labels` is: access is decided on every request, and a
      # containment test on one row is not a join to `group_members`.
      add :groups,
          ConfluencePhxMirror.Migration.list_type(:string),
          ConfluencePhxMirror.Migration.list_options(null: false)
    end
  end
end
