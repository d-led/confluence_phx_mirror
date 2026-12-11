defmodule ConfluencePhxMirror.Repo.Migrations.IndexPagesAuthorName do
  @moduledoc """
  Who the content names, answered from an index instead of from every page.

  `/admin/identities` and the reader's people directory both ask "everybody the
  pages name", which is `group by author_account_id` over the pages table with
  `max(author_name)`. `pages_author_recent_index` (`author_account_id,
  external_updated_at DESC`) can order by the author, but it has no
  `author_name`, so each row it finds costs a heap visit to a wide table — and
  the aggregate is a scan of the whole table either way: on a 130 057-page
  development mirror, where only two people wrote everything, the question cost
  **215 ms** and 130 056 rows had to be read to answer it.

  `(author_account_id, author_name)` answers it index-only: the same query is
  **17 ms** on that mirror, and the screen asks it twice, once to count the
  people and once to page them. The index is **1 MB** there — a mirror's author
  ids repeat, so it compresses — and it is partial on `where author_account_id is
  not null`, the filter every one of these queries carries, so anonymous pages
  cost it nothing.

  What this does not fix is the shape: a person's list still comes from a pass
  over the pages. A mirror large enough for that to hurt would want a summary
  table beside `spaces_with_counts`, which is a different change.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    ConfluencePhxMirror.Migration.create_index(:pages, [:author_account_id, :author_name],
      where: "author_account_id is not null",
      concurrently: true,
      name: :pages_author_name_index
    )
  end
end
