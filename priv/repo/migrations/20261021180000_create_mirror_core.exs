defmodule ConfluencePhxMirror.Repo.Migrations.CreateMirrorCore do
  @moduledoc """
  Content tables of the mirror.

  The mirror is a cache, not a system of record: pages keep the Confluence
  identity (`confluence_id`) plus the last mirrored version. `labels` and
  `ancestors` are denormalised arrays so that label and tree filters are
  answered from a GIN index on the page's own row instead of a join to another
  table and a walk up the tree (`ConfluencePhxMirror.Migration.search_index/2`
  builds the index, or the equivalent in the tool).

  Two rules run through the whole file:

    * a row is identified by the *site's* name for it — a page's
      `confluence_id`, a space's `key` — and the local `id` exists only to be
      pointed at. A re-sync updates the row it already has, which is why those
      columns are unique rather than merely indexed;
    * whatever the mirror itself owns is deleted with it (`on_delete:
      :delete_all`), while a page's *parent* is only nilified: a page whose
      parent went is still a page somebody may hold a link to, and the next
      listing puts it back in the tree.
  """
  use Ecto.Migration

  def change do
    # The space key is the identity: what a URL and a space filter address. The
    # mirror keeps it upper-cased (`source_key`, added later, carries the site's
    # own spelling for routes that are case-sensitive), so one space cannot
    # arrive twice by being spelled differently.
    create table(:spaces) do
      add :key, :string, null: false
      add :name, :string, null: false
      add :type, :string, null: false, default: "global"
      add :description, :text
      add :homepage_confluence_id, :bigint
      add :external_url, :string
      add :synced_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:spaces, [:key])

    # `status` is Confluence's own word for the row — `current` or `archived` —
    # and it is what a search filter offers, so it is stored rather than
    # inferred. `slug` is the title as Confluence spells a URL segment; see
    # `SlugTitlesLikeConfluence` for the rule.
    create table(:pages) do
      add :confluence_id, :bigint, null: false
      add :space_id, references(:spaces, on_delete: :delete_all), null: false
      add :parent_id, references(:pages, on_delete: :nilify_all)
      add :type, :string, null: false, default: "page"
      add :status, :string, null: false, default: "current"
      add :title, :string, null: false
      add :slug, :string, null: false
      add :author_name, :string
      add :author_account_id, :string
      add :body_storage, :text
      add :body_export, :text
      add :body_text, :text

      add :labels,
          ConfluencePhxMirror.Migration.list_type(:string),
          ConfluencePhxMirror.Migration.list_options(null: false)

      # The page's path from the space's root, as the site reports it: a tree
      # filter is then a containment test on one row instead of a recursive
      # walk over `parent_id`.
      add :ancestors,
          ConfluencePhxMirror.Migration.list_type(:bigint),
          ConfluencePhxMirror.Migration.list_options(null: false)

      add :version_number, :integer, null: false, default: 1
      add :version_message, :string
      add :external_url, :string
      add :external_created_at, :utc_datetime
      add :external_updated_at, :utc_datetime
      add :synced_at, :utc_datetime
      add :deleted_at, :utc_datetime
      # Never null, so that an expression index over it has nothing to skip:
      # `to_tsvector(NULL)` is NULL and the row silently leaves the full-text
      # index. `search_text` is maintained by the renderer, not by the site.
      add :search_text, :text, null: false, default: ""
      timestamps(type: :utc_datetime)
    end

    create unique_index(:pages, [:confluence_id])
    # The space tree, in the order it is drawn: one space's live pages, of one
    # type, by title.
    create index(:pages, [:space_id, :type, :title])
    create index(:pages, [:parent_id])
    # What an incremental pull asks for: the pages the site reports changed
    # since the last run.
    create index(:pages, [:external_updated_at])
    # GIN on the server, a plain index plus FTS5 in the tool — see
    # `ConfluencePhxMirror.Migration.search_index/2`.
    ConfluencePhxMirror.Migration.search_index(:pages, [:labels])
    ConfluencePhxMirror.Migration.search_index(:pages, [:ancestors])

    # The truth about labels is `page_labels`; each page also carries the list
    # on its own row, because a listing draws a page's labels with the page and
    # a join per row would be a statement per card.
    create table(:labels) do
      add :name, :string, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:labels, [:name])

    create table(:page_labels) do
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :label_id, references(:labels, on_delete: :delete_all), null: false
    end

    create unique_index(:page_labels, [:page_id, :label_id])
    # The reverse question — which pages carry this label — is the one a label
    # listing asks.
    create index(:page_labels, [:label_id])

    # A file is identified on the site by its id; within a page it is also
    # addressed by its filename, because that is what the page's own body links
    # to. Two rows with one filename would be two answers to one link.
    create table(:attachments) do
      add :confluence_id, :bigint, null: false
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :filename, :string, null: false
      add :media_type, :string, null: false, default: "application/octet-stream"
      add :byte_size, :bigint
      add :version_number, :integer, null: false, default: 1
      add :download_url, :string
      add :blob_key, :string
      add :sha256, :string
      add :external_updated_at, :utc_datetime
      add :synced_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:attachments, [:confluence_id])
    create unique_index(:attachments, [:page_id, :filename])
    # What a deleted page's files are found by when their bytes are discarded.
    create index(:attachments, [:blob_key])

    # A comment hangs off a page and may answer another comment; the thread is
    # read in the site's order, not in the order this mirror happened to store
    # it, so the index carries the site's timestamp.
    create table(:comments) do
      add :confluence_id, :bigint, null: false
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :parent_id, references(:comments, on_delete: :nilify_all)
      add :author_name, :string
      add :author_account_id, :string
      add :body_export, :text
      add :body_text, :text
      add :external_url, :string
      add :external_created_at, :utc_datetime
      add :synced_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:comments, [:confluence_id])
    create index(:comments, [:page_id, :external_created_at])

    # A link is stored twice over: by the page it was found on (what the page
    # draws) and by the page it points at (what a reader sees as a backlink).
    # `target_confluence_id` is the link as the site named its target, which is
    # how a link to a page the mirror has not read yet is kept and then
    # resolved — `Mirror.relink_links/2` rewrites the row when that page
    # arrives, so the second index also answers "who is still waiting for this
    # page?".
    create table(:links) do
      add :source_page_id, references(:pages, on_delete: :delete_all), null: false
      add :target_page_id, references(:pages, on_delete: :nilify_all)
      add :target_confluence_id, :bigint
      add :href, :text, null: false
      add :kind, :string, null: false, default: "external"
      add :label, :string
      timestamps(type: :utc_datetime)
    end

    create index(:links, [:source_page_id])
    create index(:links, [:target_page_id])
    create index(:links, [:target_confluence_id])
  end
end
