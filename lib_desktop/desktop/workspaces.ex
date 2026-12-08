defmodule ConfluencePhxMirror.Desktop.Workspaces do
  @moduledoc """
  The library: every workspace on this machine in one folder, and which one the
  window is looking at.

  One tool used to mean one site: the catalogue and the attachments sat directly
  in the application's data folder, and the only way to mirror another site was
  to lose the first. A person who mirrors a wiki usually mirrors two — an intranet
  and a product space, or a client's site and their own — and a copy per site is
  not an answer, because a copy of the tool is a second window, a second port and
  a second token to paste.

  So the data folder is a *library* now. It holds `workspaces.json`, which names
  the folders and says which is current, and one folder per site beside it:

      ~/Library/Application Support/confluence-export/
        workspaces.json            which folders exist, and which is open
        acme.atlassian.net/        one workspace
          settings.json            the site, the account, how it signs in
          catalogue.db             what has been mirrored
          blobs/                   the attachments
        confluence.example.com/    another
        …

  A workspace is a folder; the folder's name is the site's address, so the file
  manager is already an honest list of what this machine mirrors. Anything the
  person chose to keep outside the library stays where it is and is registered by
  path (`root`), because a folder on another disk is a decision too.

  ## One workspace that predates the library

  The first install of the tool put the catalogue in the library folder itself.
  That folder is not moved behind anybody's back: it is read as a workspace whose
  root *is* the library (`shared?/1`), it works exactly as it did, and the screen
  says so and offers the one press that moves it into a folder of its own
  (`move/1`). Moving is a rename inside one directory — the same bytes, the same
  volume — so there is nothing to lose if the disk fills half way.

  ## Nothing here is configuration

  `config/*.exs` is read before the application starts and before there is anyone
  to ask; this is read at boot and whenever the window changes it. The seam for
  the suite is `:workspace_home`, a folder the tests build — a library, not a
  single file, because there is more than one workspace to describe now.
  """

  require Logger

  @app :confluence_phx_mirror
  @app_name "confluence-export"

  # The library's own record: which folders exist, which is open, and the port a
  # window prefers. Machine-level facts, which is why they are not inside a
  # workspace: two workspaces share one window and one port.
  @record "workspaces.json"

  # What a workspace folder says about itself: the site, the account, the edition
  # and the way it signs in. Beside the catalogue, because it describes *that*
  # catalogue, and it is the file an earlier version of the tool wrote.
  @settings "settings.json"

  @typedoc "One workspace, as the screen needs to describe it."
  @type entry :: %{
          slug: String.t(),
          name: String.t() | nil,
          root: Path.t(),
          site: String.t() | nil,
          edition: String.t(),
          current?: boolean(),
          shared?: boolean()
        }

  # ---------------------------------------------------------------------------
  # Where
  # ---------------------------------------------------------------------------

  @doc """
  The library: the one folder every workspace lives in.

  Overridable with `:workspace_home` (the suite's seam) and, for a machine where
  the data directory is elsewhere, `CONFLUENCE_EXPORT_HOME` — an application's
  data directory is the right default and not the only possible answer.
  """
  @spec home() :: Path.t()
  def home do
    Application.get_env(@app, :workspace_home) || from_env("CONFLUENCE_EXPORT_HOME") ||
      :filename.basedir(:user_data, @app_name)
  end

  @doc "The file that names the folders and says which one is open."
  @spec record_file() :: Path.t()
  def record_file, do: Path.join(home(), @record)

  @doc "The record that describes one workspace: its site, account and edition."
  @spec settings_file(Path.t()) :: Path.t()
  def settings_file(root), do: Path.join(root, @settings)

  @doc """
  The folder the open workspace keeps its catalogue in.

  The current workspace's own folder, or — before anything is recorded — a
  folder of its own inside the library, so that a first run has somewhere to
  write that is not the library's own surface.
  """
  @spec root() :: Path.t()
  def root do
    case current_entry() do
      nil -> Path.join(home(), "workspace")
      entry -> entry.root
    end
  end

  # ---------------------------------------------------------------------------
  # What is here
  # ---------------------------------------------------------------------------

  @doc """
  Every workspace the library holds, by name, with the open one marked.

  Read, never written: a screen that lists workspaces must not be the thing that
  creates the record — the same rule the readiness check follows.
  """
  @spec list() :: [entry()]
  def list do
    record = read()

    record["workspaces"]
    |> Enum.map(fn {slug, folder} -> describe(slug, folder, record["current"]) end)
    |> Enum.sort_by(&String.downcase(&1.name || &1.slug))
  end

  @doc "The slug of the open workspace, or `nil` before one is recorded."
  @spec current() :: String.t() | nil
  def current, do: read()["current"]

  @doc "The open workspace's entry, or `nil`."
  @spec current_entry() :: entry() | nil
  def current_entry do
    record = read()

    case record["current"] do
      nil ->
        nil

      slug ->
        case Map.get(record["workspaces"], slug) do
          nil -> nil
          folder -> describe(slug, folder, slug)
        end
    end
  end

  @doc """
  Whether this workspace's files sit in the library itself.

  A workspace from before the library did, and the screen says so rather than
  leaving a person to compare paths. Moving it is their press, not something that
  happens at boot: it is their data.
  """
  @spec shared?(map() | nil) :: boolean()
  def shared?(nil), do: false
  def shared?(entry), do: Path.expand(entry.root) == Path.expand(home())

  @doc """
  The folder a workspace of this name would use, before it exists.

  What the form shows as the name of the new workspace: the site's address, which
  is what a person recognises in a file manager.
  """
  @spec suggested_slug(String.t() | nil) :: String.t()
  def suggested_slug(site), do: unique_slug(slug_for(site))

  @doc "A folder name for a site's address: `acme.atlassian.net`, `localhost-8090`."
  @spec slug_for(String.t() | nil) :: String.t()
  def slug_for(site) do
    case ConfluencePhxMirror.SiteUrl.normalize(site) do
      nil -> "workspace"
      url -> url |> address() |> sanitise()
    end
  end

  @doc """
  A folder name nobody is using yet: the name itself, or the first free suffix.

  Two sites can spell the same host (`localhost:8090` and `localhost:8090` on two
  machines is one folder, but a DC install and a proxy on two ports are two), and
  a copied folder is a folder. The suffix keeps both, rather than refusing the
  second or overwriting the first.
  """
  @spec unique_slug(String.t()) :: String.t()
  def unique_slug(base) do
    taken = read()["workspaces"] |> Map.keys() |> MapSet.new()

    [base | Enum.map(2..99, &"#{base}-#{&1}")]
    |> Enum.find(&(not taken?(&1, taken)))
    |> case do
      nil -> base <> "-" <> Integer.to_string(System.system_time(:second))
      free -> free
    end
  end

  defp taken?(slug, taken) do
    MapSet.member?(taken, slug) or File.exists?(Path.join(home(), slug))
  end

  # ---------------------------------------------------------------------------
  # Changing what is here
  # ---------------------------------------------------------------------------

  @doc """
  Opens the workspace named `slug`.

  `{:error, :unknown_workspace}` for a name the record does not hold — a button
  from a page that has since been outdated is not a reason to create a folder
  nobody asked for.
  """
  @spec switch(String.t()) :: {:ok, entry()} | {:error, :unknown_workspace}
  def switch(slug) do
    record = read()

    case Map.get(record["workspaces"], slug) do
      nil ->
        {:error, :unknown_workspace}

      folder ->
        write(Map.put(record, "current", slug))
        {:ok, describe(slug, folder, slug)}
    end
  end

  @doc """
  Registers a workspace for `site`, in a folder of its own, and opens it.

  A site that already has a workspace is *that* workspace: two folders mirroring
  one site would be two catalogues to keep in step, and the person who typed the
  same address twice meant to come back to what they had.

  `workspace` is a folder name from the form; blank means the site's address. A
  `root` that is an absolute path is honoured as the folder — a catalogue already
  on another disk is a decision this does not undo — and is registered as it is.
  """
  @spec place(String.t(), map()) :: {:ok, entry()} | {:error, term()}
  def place(site, attrs \\ %{}) do
    if entry = by_site(site) do
      switch(entry.slug)
    else
      with {:ok, root, slug} <- folder_for(site, attrs), do: register(root, slug)
    end
  end

  @doc """
  Moves a workspace's files from the library itself into a folder of its own.

  The old layout: the catalogue, the attachments and the settings sit directly in
  the library, beside the workspace folders. This is one rename per item, inside
  one directory, with nothing copied and nothing deleted — and it refuses rather
  than merges when the target already holds a catalogue, because two catalogues
  under one name is a question for the person, not a guess for the tool.
  """
  @spec move(String.t()) :: {:ok, entry()} | {:error, term()}
  def move(slug) do
    record = read()

    case Map.fetch(record["workspaces"], slug) do
      :error ->
        {:error, :unknown_workspace}

      {:ok, folder} ->
        move(slug, folder, record)
    end
  end

  defp move(slug, folder, record) do
    entry = describe(slug, folder, slug)

    with true <- shared?(entry) || {:error, :not_shared},
         {:ok, target} <- folder(slug),
         :ok <- aim(target, entry),
         :ok <- relocate(entry.root, target) do
      record =
        record
        |> put_in(["workspaces", slug, "root"], target)
        |> Map.put("current", slug)

      write(record)
      {:ok, describe(slug, Map.fetch!(record["workspaces"], slug), slug)}
    end
  end

  # A target that already holds a catalogue belongs to somebody: moving onto it
  # would write one workspace's bytes over another's.
  defp aim(target, folder) do
    cond do
      Path.expand(target) == Path.expand(folder.root) -> {:error, :already_there}
      File.exists?(settings_file(target)) -> {:error, {:folder_taken, target}}
      true -> :ok
    end
  end

  # One entry at a time, so a failure names the file it was on and nothing that
  # already moved is left half-way: a rename is atomic per entry.
  defp relocate(from, to) do
    with :ok <- File.mkdir_p(to) do
      ["catalogue.db", "catalogue.db-wal", "catalogue.db-shm", @settings]
      |> Enum.filter(&File.exists?(Path.join(from, &1)))
      |> Enum.map(&{Path.join(from, &1), Path.join(to, &1)})
      |> Kernel.++(folders(from, to))
      |> Enum.reduce_while(:ok, fn {source, target}, :ok ->
        case File.rename(source, target) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, {:cannot_move, source, reason}}}
        end
      end)
    end
  end

  # The folders a workspace keeps beside its catalogue: the attachments, the log,
  # and the export cache (`Export.Artifact`'s `confluence-mirror-exports`). The
  # cache is rebuilt at boot, but a copy left behind in the library is a folder
  # nobody will ever clear.
  defp folders(from, to) do
    ["blobs", "logs", "confluence-mirror-exports"]
    |> Enum.filter(&File.dir?(Path.join(from, &1)))
    |> Enum.map(&{Path.join(from, &1), Path.join(to, &1)})
  end

  @doc """
  Registers a workspace whose folder already exists, and opens it.

  The library record is written with the folder's own `settings.json` untouched —
  the folder says what site it mirrors, and that is not this module's to rewrite.
  """
  @spec add(Path.t()) :: {:ok, entry()}
  def add(root), do: register(root, unique_slug(Path.basename(root)))

  defp register(root, slug) do
    record = read()
    folder = %{"root" => root, "name" => Path.basename(root), "added" => now()}

    record =
      record
      |> put_in(["workspaces", slug], folder)
      |> Map.put("current", slug)

    write(record)
    {:ok, describe(slug, folder, slug)}
  end

  # ---------------------------------------------------------------------------
  # The port — machine-level, so it lives in the library record
  # ---------------------------------------------------------------------------

  @doc "The port a window prefers, or `nil` when nobody has said."
  @spec port() :: :inet.port_number() | nil
  def port do
    record = read()

    case record["port"] do
      port when is_integer(port) and port > 0 and port < 65_536 -> port
      _unset -> legacy_port()
    end
  end

  @doc "Records the port a window prefers, beside the folders."
  @spec put_port(:inet.port_number()) :: :ok
  def put_port(port) when is_integer(port) do
    read() |> Map.put("port", port) |> write()
  end

  # A workspace from before the library kept the port in its own settings file.
  # Honouring it once is how the value survives the move; the record above wins
  # as soon as anything records one.
  defp legacy_port do
    case settings_of(root())["port"] do
      port when is_integer(port) and port > 0 and port < 65_536 -> port
      _unset -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # The record
  # ---------------------------------------------------------------------------

  @doc """
  The record as it stands, in the shape this module works with.

  Three shapes arrive here, and two of them are older than the library:

    * not there at all, with a `settings.json` beside it — the first install of
      the tool, whose one workspace is the library folder itself;
    * a single workspace's record, with `site` and sometimes `root` — an install
      that had already chosen a folder;
    * the library's own record.

  The first two are read as one workspace at the library (or at the `root` they
  named). Nothing moves until `move/1` is pressed: an older workspace keeps
  working exactly as it did, and the screen offers the tidier layout.
  """
  @spec read() :: map()
  def read do
    case decode(record_file()) do
      nil -> read_flat()
      record -> shape(record)
    end
  end

  defp read_flat do
    case decode(settings_file(home())) do
      nil -> empty()
      settings -> shape(settings)
    end
  end

  defp empty, do: %{"current" => nil, "workspaces" => %{}}

  # A workspace's own record, read as a library of one. The `root` it named is
  # honoured — a folder on another disk is a decision — and a record without one
  # is the library's own first workspace.
  defp shape(%{"workspaces" => workspaces} = record) when is_map(workspaces) do
    Map.merge(empty(), record)
  end

  defp shape(%{} = settings) do
    root = absolute(settings["root"]) || home()
    slug = slug_for(settings["site"])

    # Named after the site, not after the library folder it happens to sit in:
    # that folder is this tool's own, and "confluence-export" says nothing about
    # what is mirrored. It is also the name `move/1` gives the folder.
    %{
      "current" => slug,
      "port" => settings["port"],
      "workspaces" => %{slug => %{"root" => root, "name" => slug}}
    }
  end

  defp write(record) do
    File.mkdir_p!(home())
    File.write!(record_file(), JSON.encode_to_iodata!(record))
    :ok
  end

  defp decode(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{} = decoded} when map_size(decoded) > 0 <- JSON.decode(contents) do
      decoded
    else
      {:error, :enoent} ->
        nil

      other ->
        Logger.warning("ignoring unreadable #{path}: #{inspect(other)}")
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # One workspace, described
  # ---------------------------------------------------------------------------

  defp describe(slug, folder, current) do
    root = folder["root"] || Path.join(home(), slug)

    %{
      slug: slug,
      # The folder's own name, or the site's address when the folder is one this
      # module made: the site is what a person recognises.
      name: folder["name"] || Path.basename(root),
      root: root,
      site: settings_of(root)["site"] |> blank(),
      edition: edition(settings_of(root)["edition"]),
      current?: slug == current,
      shared?: Path.expand(root) == Path.expand(home())
    }
  end

  defp settings_of(root) do
    decode(settings_file(root)) || %{}
  end

  defp edition("data_center"), do: "data_center"
  defp edition(_cloud), do: "cloud"

  defp by_site(site) do
    Enum.find(list(), &(is_binary(&1.site) and ConfluencePhxMirror.SiteUrl.same?(&1.site, site)))
  end

  # The folder a new workspace gets, and the name it is registered under. The name
  # is decided here, once: deciding it again after the folder exists would suffix
  # the folder against itself.
  defp folder_for(site, attrs) do
    slug = unique_slug(named(attrs, site))

    with {:ok, root} <- folder(slug),
         {:ok, root} <- create(root) do
      {:ok, root, slug}
    end
  end

  # A workspace is a folder of the library and nowhere else. Every slug becomes a
  # path here and nowhere else, and the path is *compared* with the library
  # rather than trusted: `..`, an absolute name, a nested name and a name that
  # only looks like one all answer the same way, because what is checked is the
  # parent of the result. A form field naming a path is not a folder — the last
  # version of this honoured one, and a `root` in the request wrote a catalogue
  # wherever it said.
  defp folder(slug) do
    home = Path.expand(home())
    root = Path.expand(Path.join(home, slug))

    if Path.dirname(root) == home, do: {:ok, root}, else: {:error, :outside_library}
  end

  # The name a person typed into the form, or the site's own address, made into
  # something a file manager shows without surprises.
  defp named(attrs, site) do
    case blank(attrs[:workspace] || attrs["workspace"]) do
      nil -> slug_for(site)
      name -> sanitise(name)
    end
  end

  defp create(path) do
    case File.mkdir_p(path) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, {:cannot_create, path, reason}}
    end
  end

  # The address a person typed, as a folder name: the host, and the port only when
  # the URL spells one that is not the scheme's own — `localhost:8090` and
  # `localhost:8091` are two sites, and `https://acme.example.com:443` is not a
  # third spelling of `https://acme.example.com`.
  defp address(url) do
    case URI.parse(url) do
      %URI{host: host, port: port, scheme: scheme} when is_binary(host) and host != "" ->
        if is_integer(port) and port != URI.default_port(scheme || "https") do
          host <> "-" <> Integer.to_string(port)
        else
          host
        end

      _no_host ->
        url
    end
  end

  defp sanitise(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9.-]+/, "-")
    |> String.replace(~r/-{2,}/, "-")
    |> String.trim("-.")
    |> String.slice(0, 60)
    |> case do
      "" -> "workspace"
      "." -> "workspace"
      slug -> slug |> String.trim_trailing(".") |> avoid_reserved()
    end
  end

  # Names the filesystem already owns: a folder called `con` cannot exist on
  # Windows, and `workspaces.json` is the library's own record. A name that lands
  # on one gets a suffix rather than an error — the person meant a folder, not a
  # device file — and the record file is out of reach either way, because a
  # folder is a directory and the record is a file.
  @reserved ~w(con prn aux nul com1 com2 com3 com4 com5 com6 com7 com8 com9
               lpt1 lpt2 lpt3 lpt4 lpt5 lpt6 lpt7 lpt8 lpt9 workspaces.json)

  defp avoid_reserved(slug) do
    if slug in @reserved, do: slug <> "-folder", else: slug
  end

  defp absolute(nil), do: nil
  defp absolute(path) when is_binary(path) and path != "", do: Path.expand(path)
  defp absolute(_not_a_path), do: nil

  defp blank(nil), do: nil
  defp blank(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp from_env(name) do
    case System.get_env(name) do
      nil -> nil
      "" -> nil
      value -> value
    end
  end
end
