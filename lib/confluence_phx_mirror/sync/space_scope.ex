defmodule ConfluencePhxMirror.Sync.SpaceScope do
  @moduledoc """
  Which spaces a run may import.

  Two lists decide it, and they add up rather than override:

    * the deployment's own keys — `CM_SPACES`, the floor, fixed at boot;
    * the ones an administrator added on the settings screen — `sync.spaces`.

  Neither naming anything means `:all`, which is how a mirror behaves when
  nobody has said otherwise: no setting, no change in behaviour.

  Once the deployment names spaces, the runtime list can only **widen** it.
  That is deliberate. Removing a key at runtime would narrow a mirror by
  accident, and a key the environment still names would reappear at the next
  boot anyway, so the screen would be lying about what is in force.

  When the deployment names nothing, the runtime list *is* the whitelist — the
  first key entered on a mirror that was holding everything narrows it to that
  key, and the next run trashes the rest (softly: rows stay, and naming them
  again brings them back). The settings screen says so where the field is.
  """

  import Ecto.Query, only: [from: 2]

  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Mirror.Space
  alias ConfluencePhxMirror.Settings

  @doc "The space keys a run may import, or `:all`."
  @spec wanted() :: :all | [String.t()]
  def wanted do
    case {configured(), added()} do
      {:all, []} -> :all
      {:all, added} -> added
      {keys, []} -> keys
      {keys, added} -> Enum.uniq(keys ++ added)
    end
  end

  @doc """
  Whether a run may start at all.

  A mirror open to everything is a normal deployment. A *tool* open to
  everything is not: the desktop app has no business reading a whole site the
  person never chose, at their rate limit. So the tool refuses until a space is
  named, and both the queue and the screens ask here rather than each deciding
  for itself.
  """
  @spec refusal() :: :ok | {:error, :no_spaces_chosen}
  def refusal do
    if tool?() and wanted() == :all, do: {:error, :no_spaces_chosen}, else: :ok
  end

  @doc "Whether space `key` may be imported, given a scope already read by `wanted/0`."
  @spec import?(:all | [String.t()], String.t()) :: boolean()
  def import?(:all, _key), do: true
  def import?(keys, key) when is_list(keys), do: Space.normalise_key(key) in keys

  @doc "Whether space `key` may be imported."
  @spec import?(String.t()) :: boolean()
  def import?(key), do: import?(wanted(), key)

  @doc """
  A space query narrowed to the spaces this mirror is configured to keep.

  A space outside the sync set — one neither `CM_SPACES` nor the spaces screen
  names — is not part of this mirror: the next run that meets it trashes it, and
  until that run the row is still here. A list that showed it would offer a
  reader a space the sync is about to take away, so every listing of spaces asks
  this, not only the run.

  `:all` — nobody named anything — keeps everything, which is how a mirror open
  to its whole site behaves.
  """
  @spec in_scope(Ecto.Queryable.t()) :: Ecto.Queryable.t()
  def in_scope(query) do
    case wanted() do
      :all -> query
      keys -> from(s in query, where: s.key in ^keys)
    end
  end

  defp tool?, do: Application.get_env(:confluence_phx_mirror, :desktop_tool, false)

  @doc "The keys the deployment fixes at boot, normalised."
  @spec fixed() :: [String.t()]
  def fixed do
    case configured() do
      :all -> []
      keys -> keys
    end
  end

  @doc "The keys an administrator added at runtime."
  @spec added() :: [String.t()]
  def added, do: Enum.map(Settings.wanted_spaces(), &Space.normalise_key/1)

  @doc """
  Whether the runtime list is, on its own, the whole whitelist.

  True when the deployment names no space and an administrator has named some.
  It is the state the settings screen has to warn about: `[]` and `:all` are one
  scope here, so emptying that list hands the mirror back to the whole site —
  not to no spaces.
  """
  @spec narrowed?() :: boolean()
  def narrowed?, do: fixed() == [] and added() != []

  @doc """
  Adds `key` to the runtime list.

  Idempotent, and never duplicates what the deployment already names: a key the
  environment fixes is in force whether or not it is written down here.
  """
  @spec add(String.t(), Audit.actor()) :: {:ok, map()} | {:error, term()}
  def add(key, actor) do
    key = Space.normalise_key(key)
    keys = added()

    if key in keys or key in fixed() do
      {:ok, %{"sync.spaces" => keys}}
    else
      Settings.update(%{"sync.spaces" => keys ++ [key]}, actor)
    end
  end

  @doc """
  Takes `key` back out of the runtime list.

  A key the environment names stays in force: the variable would restore it at
  the next boot, so removing it here would only make the screen disagree with
  the run.
  """
  @spec remove(String.t(), Audit.actor()) :: {:ok, map()} | {:error, term()}
  def remove(key, actor) do
    Settings.update(%{"sync.spaces" => added() -- [Space.normalise_key(key)]}, actor)
  end

  # `CM_SPACES` lives in the configured client's own configuration, where the
  # environment writes it and where `/admin/settings` reports it. The demo and
  # synthetic sources have no site spaces to name, so they hold everything.
  defp configured do
    case ConfluencePhxMirror.Sites.source_config()[:spaces] do
      nil -> :all
      :all -> :all
      [] -> :all
      keys when is_list(keys) -> Enum.map(keys, &Space.normalise_key/1)
    end
  end
end
