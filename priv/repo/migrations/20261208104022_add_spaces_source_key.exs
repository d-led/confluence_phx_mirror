defmodule ConfluencePhxMirror.Repo.Migrations.AddSpacesSourceKey do
  use Ecto.Migration

  def change do
    # The key as the upstream site spells it. The mirror keeps its own
    # upper-cased identity in `key` — safe on Cloud — but a Data Center install
    # can hold `ds`, and its routes are case-sensitive, so the client has to be
    # handed the site's own spelling. NULL means "same as key": every existing
    # row, and every Cloud site.
    alter table(:spaces) do
      add :source_key, :string
    end
  end
end
