defmodule ConfluencePhxMirror.Export.Folder do
  @moduledoc """
  The folder an export writes to, and the one setting that moves it.

  A prepared archive of a whole site is hundreds of megabytes, so it is written
  to a file rather than held in memory, and a file needs a folder: `CM_EXPORT_TMP_DIR`
  when the deployment names one, `<user data>/confluence_phx_mirror` otherwise —
  the operator's own data directory, the same place the plugins folder lives.

  It is deliberately *not* the OS temporary directory. A temporary folder is
  emptied whenever the machine decides to, on some systems it is not the same
  disk as the rest of the data, and "where did my export go" should not depend
  on a system housekeeping policy. The temporary directory is the answer only
  when there is no home to write into at all — a container that set neither.
  """

  @app :confluence_phx_mirror
  @name "confluence_phx_mirror"
  @subdir "confluence-mirror-exports"

  @doc """
  The folder archives are written to, and where a streaming export spools the
  search index while it builds it.

  One folder for both, because both are the same build's files — the archive and
  the index inside it. Whoever writes creates it; `ConfluencePhxMirror.Export.Artifact`
  empties it at boot, because what it holds is a cache.
  """
  @spec dir() :: Path.t()
  def dir, do: dir_in(root())

  @doc "The exports folder inside `folder` — the name the deployment's own folder gets."
  @spec dir_in(Path.t()) :: Path.t()
  def dir_in(folder), do: Path.join(folder, @subdir)

  @doc """
  What the deployment chose — `CM_EXPORT_TMP_DIR` — else the data directory, and
  the temporary directory only when there is no writable home at all.
  """
  @spec root() :: Path.t()
  def root do
    configured = configured_root()

    case :persistent_term.get({__MODULE__, :root}, nil) do
      {^configured, root} -> root
      _other -> remember(configured)
    end
  end

  # Resolved once per configured value: proving a directory is writable costs a
  # syscall, and every download asks this question.
  defp configured_root do
    case Application.get_env(@app, :export_tmp_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _unset -> nil
    end
  end

  defp remember(nil) do
    root = writable(data_home()) || System.tmp_dir!()
    :persistent_term.put({__MODULE__, :root}, {nil, root})
    root
  end

  defp remember(configured) do
    :persistent_term.put({__MODULE__, :root}, {configured, configured})
    configured
  end

  defp data_home, do: :filename.basedir(:user_data, @name) |> to_string()

  # A home directory that cannot be created — a container with no writable home
  # at all — is not a folder to write into, and the temporary directory is then
  # the honest answer. The path is the operating system's data directory for this
  # application, computed here; nothing a request carries reaches it.
  # sobelow_skip ["Traversal.FileModule"]
  defp writable(path) do
    case File.mkdir_p(path) do
      :ok -> path
      {:error, _reason} -> nil
    end
  end
end
