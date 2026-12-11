defmodule ConfluencePhxMirror.Repo.Migrations.CreateAccountsAndNotifications do
  @moduledoc """
  Mirror-local accounts (never Confluence accounts), API tokens, magic-link
  login tokens, subscriptions and the notification outbox.
  """
  use Ecto.Migration

  def change do
    # The address is the identity: one person, one row, whatever case they typed
    # it in — so the unique index is over `lower(email)` and doubles as the
    # lookup a sign-in does.
    create table(:users) do
      add :email, :string, null: false
      add :display_name, :string
      add :role, :string, null: false, default: "member"
      add :last_sign_in_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:users, ["lower(email)"])

    # Only the hash is stored; the token itself is shown once, at creation. The
    # prefix is the first characters of it, kept so a person can tell their
    # tokens apart in a list without any of them being recoverable from here.
    create table(:api_tokens) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :token_hash, :string, null: false
      add :token_prefix, :string, null: false
      add :last_used_at, :utc_datetime
      add :expires_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:api_tokens, [:token_hash])
    create index(:api_tokens, [:user_id])

    # A magic link is used once (`used_at`) and dies on its own (`expires_at` is
    # required, because a link that never expires is a password in an inbox).
    create table(:login_tokens) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :token_hash, :string, null: false
      add :expires_at, :utc_datetime, null: false
      add :used_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:login_tokens, [:token_hash])
    create index(:login_tokens, [:user_id])

    # A target is a page or a space, so there is no foreign key to point: the
    # pair is the target, and the unique index is what makes subscribing twice
    # the same subscription rather than two notifications per change.
    create table(:subscriptions) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :target_type, :string, null: false
      add :target_id, :bigint, null: false
      add :frequency, :string, null: false, default: "instant"
      timestamps(type: :utc_datetime)
    end

    create unique_index(:subscriptions, [:user_id, :target_type, :target_id])
    # The other direction: who is waiting on this page or space.
    create index(:subscriptions, [:target_type, :target_id])

    # An outbox. A row is a message somebody is owed: `delivered_at` null means
    # it is still waiting, and `error` keeps the reason a delivery failed
    # visible instead of silent. `page_id` is nilified rather than deleted, so
    # purging a page does not erase the record that somebody was told about it.
    create table(:notifications) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :subject, :string, null: false
      add :body, :text, null: false
      add :page_id, references(:pages, on_delete: :nilify_all)
      add :delivered_at, :utc_datetime
      add :error, :text
      timestamps(type: :utc_datetime)
    end

    create index(:notifications, [:user_id, :inserted_at])
    # The worker's own question: what is still owed, oldest first.
    create index(:notifications, [:delivered_at])
  end
end
