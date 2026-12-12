defmodule ConfluencePhxMirror.Accounts.EnsureUserRaceTest do
  @moduledoc """
  Two requests for the same *new* address, arriving together.

  A proxy that authenticates every request makes this a question of load, not of
  luck: both requests read "no such user" and both insert. The insert is allowed
  to lose — the loser's row is refused by the unique index and the row that
  took the address is read back — so one account exists and both requests get
  it.

  The interleaving is arranged rather than hoped for, and it needs two
  connections that really commit: the winner holds its insert open until the
  loser is visibly waiting on the index, then commits. The suite is boxed in a
  transaction that never commits, so this module runs beside the database
  instead (`Sandbox.mode(:auto)`) and removes what it wrote.
  """

  # Postgres only: the wait is observed in `pg_locks`, and the sandbox dance
  # below is written for a server the suite can talk to without a transaction.
  use ExUnit.Case, async: false

  @moduletag :postgres_only

  import Ecto.Query

  alias ConfluencePhxMirror.Accounts
  alias ConfluencePhxMirror.Accounts.User
  alias ConfluencePhxMirror.Audit.Event
  alias ConfluencePhxMirror.Repo

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    :ok
  end

  test "two requests for one address make one account, and both get it" do
    email = "race-#{System.unique_integer([:positive])}@example.com"
    on_exit(fn -> forget(email) end)

    parent = self()

    # The winner is a real caller: it reads nothing, inserts, and then waits
    # inside its own transaction so the loser can meet the index.
    winner =
      Task.async(fn ->
        {:ok, user} =
          Repo.transaction(fn ->
            {:ok, user} = Accounts.ensure_user(email)
            send(parent, :winner_inserted)

            receive do
              :commit -> user
            after
              10_000 -> exit(:no_commit_asked_for)
            end
          end)

        user
      end)

    assert_receive :winner_inserted

    loser = Task.async(fn -> Accounts.ensure_user(email) end)

    # The winner's transaction is still open, so the loser read nothing and is
    # now waiting on the index. Committing is what turns its wait into the
    # collision `ensure_user/2` is built for.
    await_waiting_on_a_lock()
    send(winner.pid, :commit)

    assert {:ok, %User{} = came_back} = Task.await(loser)
    assert came_back.email == email

    assert %User{id: id} = Task.await(winner)
    assert came_back.id == id, "both requests answer for the one account"

    assert Repo.aggregate(from(u in User, where: u.email == ^email), :count) == 1

    # One account was created, so one line says so: the loser's insert never
    # happened, and a second line would be news about a user that does not
    # exist.
    created =
      Repo.all(
        from(e in Event, where: e.action == "user.created" and e.entity_id == ^to_string(id))
      )

    assert length(created) == 1
  end

  # Waiting, not sleeping: the question is "is somebody blocked on a lock", and
  # the database is asked until the answer is yes (or the bound runs out).
  defp await_waiting_on_a_lock(attempts \\ 300) do
    %{rows: [[waiting]]} = Repo.query!("SELECT count(*) FROM pg_locks WHERE NOT granted")

    cond do
      waiting > 0 -> :ok
      attempts == 0 -> flunk("the second writer never waited on the index")
      true -> await_waiting_on_a_lock(attempts - 1)
    end
  end

  defp forget(email) do
    id = Repo.one(from u in User, where: u.email == ^email, select: u.id)

    if id do
      Repo.delete_all(from e in Event, where: e.entity_id == ^to_string(id))
      Repo.delete_all(from u in User, where: u.id == ^id)
    end

    :ok
  end
end
