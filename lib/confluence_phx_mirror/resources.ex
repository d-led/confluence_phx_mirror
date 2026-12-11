defmodule ConfluencePhxMirror.Resources do
  @moduledoc """
  What the mirror costs to keep: the mount its attachments live on, the room
  left on that device, and the database behind it.

  The mount is answered from the last measurement rather than measured on the
  spot. An admin screen re-reads its numbers every five seconds, and a mirror
  can hold a hundred thousand attachment files: walking that tree on every tick
  would cost more than every query on the page together. One process walks it
  once a minute and remembers the answer (`refresh/0` measures immediately).

  The database is asked every time — its size is a catalogue lookup in Postgres
  and a file's size in SQLite — because while a sync runs those are the numbers
  an operator watches move.
  """

  use GenServer

  alias ConfluencePhxMirror.Blobs.LocalStore
  alias ConfluencePhxMirror.Resources.Device

  @measure_ms 60_000

  # Which figures the store can answer, decided when the adapter is — see
  # `database/0`.
  @adapter Application.compile_env(
             :confluence_phx_mirror,
             :repo_adapter,
             Ecto.Adapters.Postgres
           )

  @database_label if @adapter == Ecto.Adapters.SQLite3, do: "SQLite", else: "Postgres"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # The last measurement, published where a reader can reach it without asking
  # the server. See `mount/0`.
  @mount_key {__MODULE__, :mount}

  @doc """
  The blob mount as last measured, with the device it lives on.

  Returns `%{path:, used_bytes:, files:, device:, measured_at:}`, where
  `device` is `%{mount:, total_bytes:, used_bytes:, free_bytes:, percent:}` or
  `nil` when the operating system would not say — `Device` is what asks it, and
  what each system can be asked for.
  """
  def mount do
    # The last measurement, not the next one. Asking the server would queue the
    # reader behind its own walk (`handle_info(:measure, …)`, which reads the
    # whole store), and a walk of a large store on a busy machine outlives the
    # five seconds a `GenServer.call` allows by default — which is how publishing
    # a metric killed a sync run, three times.
    case :persistent_term.get(@mount_key, nil) do
      nil -> GenServer.call(__MODULE__, :mount, :infinity)
      measured -> measured
    end
  end

  @doc "Measure the mount again now, and answer with the new numbers."
  def refresh, do: GenServer.call(__MODULE__, :refresh, :infinity)

  @doc """
  Measure one mount. `root` defaults to the configured blob store.

  Public because it is what `refresh/0` runs: a test can point it at a
  directory it made, instead of at the store the suite is writing to.
  """
  def measure(root \\ nil) do
    path = root || LocalStore.root([])
    {bytes, files} = walk(path)

    %{
      path: path,
      used_bytes: bytes,
      files: files,
      device: Device.read(path),
      measured_at: DateTime.utc_now()
    }
  end

  @database_doc """
  The running database, in bytes, and its biggest tables.

  `bytes` is the database; `tablespace_bytes` is everything the default
  tablespace holds, WAL included — the figure that grows when a sync writes hard
  and the one that fills a volume. Postgres has no function that answers "how
  much is left": there is no `statvfs` behind SQL, so free space can only be
  computed against a device size the deployment knows
  (`CM_DATABASE_CAPACITY_GB`, see `database_capacity/0`).
  """

  @database_bytes_doc """
  How big the running database is, in bytes — the cheap half of `database/0`.

  The catalogue gauges publish this every ten seconds, so it asks the cheapest
  question that answers it. `database/0` also weighs the default tablespace
  (12 ms on a 179 MB mirror, a directory walk) and every user table (21 ms),
  which a chart does not read and a screen does.
  """

  # Which figures can be asked of the store, decided when the adapter is — a
  # deployment's database is a catalogue, the tool's is a file, and the second
  # has no `pg_database_size/1` to call. Only the branch that can run is
  # compiled, which is also why there is no clause that cannot match.
  if @adapter == Ecto.Adapters.SQLite3 do
    @doc @database_doc
    def database do
      case ConfluencePhxMirror.Repo.config()[:database] do
        path when is_binary(path) -> sqlite_files(path)
        _not_a_file -> %{bytes: 0, tablespace_bytes: 0, tables: []}
      end
    end

    # SQLite keeps the database — and the write-ahead log a sync grows — in
    # files, so the size is a file's. Per-table sizes would need `dbstat`, a
    # virtual table most builds do not compile in; asked and unanswered is a
    # reason to draw nothing rather than a reason to guess.
    defp sqlite_files(path) do
      main = size_of(path)
      wal = size_of(path <> "-wal")

      %{bytes: main, tablespace_bytes: main + wal, tables: []}
    end

    defp size_of(path) do
      case File.stat(path) do
        {:ok, %{size: size}} -> size
        _unreadable -> 0
      end
    end

    @doc @database_bytes_doc
    def database_bytes do
      case ConfluencePhxMirror.Repo.config()[:database] do
        path when is_binary(path) -> size_of(path)
        _not_a_file -> 0
      end
    end
  else
    @doc @database_doc
    def database do
      %{rows: [[bytes, tablespace_bytes]]} =
        Ecto.Adapters.SQL.query!(
          ConfluencePhxMirror.Repo,
          "select pg_database_size(current_database()), pg_tablespace_size('pg_default')",
          []
        )

      # `pg_total_relation_size` per user table: a couple of catalogue lookups on
      # a schema of a few dozen tables — 21 ms on a 179 MB mirror, so it is the
      # screen's question, not the gauge's.
      %{rows: rows} =
        Ecto.Adapters.SQL.query!(
          ConfluencePhxMirror.Repo,
          "select relname, pg_total_relation_size(relid)::bigint " <>
            "from pg_stat_user_tables order by 2 desc limit 3",
          []
        )

      %{
        bytes: bytes,
        tablespace_bytes: tablespace_bytes,
        tables: Enum.map(rows, fn [name, size] -> {name, size} end)
      }
    end

    @doc @database_bytes_doc
    def database_bytes do
      %{rows: [[bytes]]} =
        Ecto.Adapters.SQL.query!(
          ConfluencePhxMirror.Repo,
          "select pg_database_size(current_database())",
          []
        )

      bytes
    end
  end

  @doc "How big the database's device is, when the deployment says so."
  def database_capacity, do: Application.get_env(:confluence_phx_mirror, :database_capacity_bytes)

  @doc """
  What the store is called, for the screen that shows its size.

  The card used to say "Postgres" on a build whose database is a file. Which
  engine this is, is decided where the adapter is, so the name comes from there
  too rather than from the screen.
  """
  @spec database_label() :: String.t()
  def database_label, do: @database_label

  @doc """
  The machine's memory, and how much of it this VM holds.

  `used_bytes` counts what cannot be handed out — the total minus the memory
  that is *available*, not the memory that is free: a healthy Linux box keeps
  most of its RAM in the page cache, and calling that "99% used" would be an
  alarm nobody should act on. `beam_bytes` is this node's own heap, which is
  the half of the answer a sync can blow up.

  `nil` when the operating system has not reported yet (memsup samples on its
  own schedule), which is a reason to draw nothing rather than a zero.
  """
  def memory do
    data = :memsup.get_system_memory_data()
    total = Keyword.get(data, :system_total_memory) || Keyword.get(data, :total_memory)
    available = Keyword.get(data, :available_memory) || Keyword.get(data, :free_memory)

    if is_integer(total) and total > 0 and is_integer(available) do
      %{
        total_bytes: total,
        available_bytes: available,
        used_bytes: total - available,
        percent: round((total - available) * 100 / total),
        beam_bytes: :erlang.memory(:total)
      }
    end
  end

  # Everything under the root, one entry at a time. `lstat` and not `stat`: a
  # symlink is not a file the store wrote, and following one could walk out of
  # the tree or round in a circle.
  defp walk(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, {0, 0}, fn entry, acc ->
          combine(acc, measure_entry(Path.join(dir, entry)))
        end)

      {:error, _missing} ->
        # A store nobody has written to yet holds nothing; that is not an error.
        {0, 0}
    end
  end

  defp measure_entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> walk(path)
      {:ok, %File.Stat{type: :regular, size: size}} -> {size, 1}
      _other -> {0, 0}
    end
  end

  defp combine({bytes, files}, {more_bytes, more_files}),
    do: {bytes + more_bytes, files + more_files}

  @impl true
  def init(_opts) do
    :timer.send_interval(@measure_ms, self(), :measure)
    {:ok, store(measure())}
  end

  @impl true
  def handle_call(:mount, _from, measured), do: {:reply, measured, measured}

  def handle_call(:refresh, _from, _measured) do
    fresh = store(measure())
    {:reply, fresh, fresh}
  end

  @impl true
  def handle_info(:measure, _measured), do: {:noreply, store(measure())}

  # One place writes what `mount/0` reads: the walk is the server's, the reading
  # is anybody's.
  defp store(measured) do
    :persistent_term.put(@mount_key, measured)
    measured
  end
end
