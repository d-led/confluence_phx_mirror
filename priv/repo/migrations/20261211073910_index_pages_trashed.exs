defmodule ConfluencePhxMirror.Repo.Migrations.IndexPagesTrashed do
  @moduledoc """
  The trash's index: the pages that are *not* live, which no index covered.

  `/admin/trash` draws three questions about the trash — how many pages are in
  it, which page is next — and each one is the same filter, `deleted_at is not
  null`, on the pages table. Nothing indexed that: `deleted_at is null` is every
  live row, so an index on the column would be the whole table, and the queries
  became scans whose cost follows the mirror rather than the trash.

  Measured on a 130 057-page development mirror whose trash was empty: the count
  took **35 ms and 10 174 buffers** to find nothing, and the screen pays it twice,
  once for the request that paints it and again for the socket that mounts it.
  With this index the same count is **0.004 ms and 1 buffer** — the index holds
  the trashed rows, so it is empty when the trash is, however large the mirror
  gets. The listing that follows it reads the same index and sorts only what it
  finds.

  A partial index is why this is cheap: it is built over `where deleted_at is not
  null`, the same shape as `pages_absent_since_index`. A deploy serves readers
  while this runs, so it is built CONCURRENTLY (see docs/operations.md).
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    ConfluencePhxMirror.Migration.create_index(:pages, [:deleted_at],
      where: "deleted_at is not null",
      concurrently: true,
      name: :pages_trashed_index
    )
  end
end
