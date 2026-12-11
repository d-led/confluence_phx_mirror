defmodule ConfluencePhxMirror.Repo.Migrations.IndexLivePagesBySpace do
  @moduledoc """
  "How many live pages does this space hold?" — asked per space, answered by an
  index that holds only live pages.

  `/admin/spaces` lists a window of spaces with their page counts, and asks how
  many spaces hold a live page at all. Both questions are about `pages` filtered
  by `deleted_at is null`, and `pages_space_recent_index` (`space_id,
  external_updated_at DESC`) *can* answer them — but it holds every page and no
  `deleted_at`, so each probe walks entries and then visits the heap to check the
  filter. Measured on a 130 057-page development mirror, the count of spaces
  holding a live page cost **150 ms** as a join over every page, and **34 ms** as
  one existence probe per space on the old index — 0.22 ms per space, which is
  heap work, not index work.

  A partial index over `where deleted_at is null` holds the answer instead: the
  same count is **1.9 ms**, 0.011 ms per space, index-only. The listing's own
  aggregate reads it too (80 ms → 64 ms with no query change; the planner still
  prefers the heap for the whole-table group-by, which is why the remaining cost
  is a query to window, not an index to add).

  The cost is one entry per live page, ~1.4 MB on that mirror, maintained on
  insert and update during a sync. Nothing else in the mirror asks a question
  that `pages_space_recent_index` cannot answer, so this index is only for the
  counted slice — the same shape as `pages_absent_since_index` and
  `pages_trashed_index`, which index the two other slices.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    ConfluencePhxMirror.Migration.create_index(:pages, [:space_id],
      where: "deleted_at is null",
      concurrently: true,
      name: :pages_live_by_space_index
    )
  end
end
