defmodule ConfluencePhxMirror.Accounts.Scope do
  @moduledoc """
  The Phoenix 1.8 scope: the authenticated context a request or LiveView runs in.

  Keeping a scope (instead of passing a user around) gives the UI and the
  contexts one stable object to ask authorisation questions of, and leaves room
  for future per-space scopes without changing every call site.

  Whether the reader administers the mirror is decided once, when the scope is
  built: it consults the config and the account's role first, which cost
  nothing, and then the membership of the synced admin groups — answered from
  the same read that fills `groups`, because every permission question narrows
  by those anyway. One page asks the question from the layout, the controller,
  the catalog and every predicate it passes through, so answering it per call
  would turn one page into several identical lookups.
  """

  alias ConfluencePhxMirror.Accounts.{Admins, User}
  alias ConfluencePhxMirror.Mirror

  defstruct user: nil, admin?: false, groups: []

  @type t :: %__MODULE__{user: User.t() | nil, admin?: boolean(), groups: [String.t()]}

  def for_user(nil), do: %__MODULE__{}

  def for_user(%User{} = user) do
    case Admins.granted_source(user) do
      nil -> scoped_by_groups(user)
      _source -> %__MODULE__{user: user, admin?: true, groups: []}
    end
  end

  # Administration through a Confluence group is the one source that has to be
  # looked up, and the reader's groups are read for every permission question
  # anyway — so the membership is answered from that list instead of asked for a
  # second time. The list the answer comes from is the synced one: a group an
  # administrator granted here, in the account screen, is not a Confluence group
  # and must not grant administration.
  defp scoped_by_groups(%User{} = user) do
    synced = synced_groups(user)
    admin? = Enum.any?(synced, &(&1 in Admins.admin_groups()))

    %__MODULE__{
      user: user,
      admin?: admin?,
      groups: if(admin?, do: [], else: Enum.uniq(granted_groups(user) ++ synced))
    }
  end

  def user(%__MODULE__{user: user}), do: user

  def admin?(%__MODULE__{admin?: admin?}), do: admin?

  @doc """
  Every group the reader carries, lower case: the ones an administrator granted
  in the admin screen, plus the memberships the sync read from Confluence.

  Resolved once, when the scope is built, because the permission rule asks for
  them inside every statement it narrows: a page view asks half a dozen times,
  and answering from the database each time cost twenty statements per request
  for one reader. Confluence ignores case in a group name, so the list is lower
  case and every comparison against it is too.
  """
  @spec groups(t()) :: [String.t()]
  def groups(%__MODULE__{groups: groups}), do: groups

  defp synced_groups(%User{} = user) do
    user
    |> User.identity_keys()
    |> Mirror.groups_of()
    |> Enum.map(&normalise_group/1)
    |> Enum.uniq()
  end

  defp granted_groups(%User{groups: groups}), do: Enum.map(groups || [], &normalise_group/1)

  defp normalise_group(name), do: name |> to_string() |> String.trim() |> String.downcase()

  @doc """
  The scope a request or socket already carries, or a fresh one for its user.

  Controllers and LiveViews ask for the scope through this rather than building
  one: the pipeline resolved the reader once, including whether they administer
  the mirror, and rebuilding it per call site asks the database again.
  """
  def from_assigns(assigns) when is_map(assigns) do
    case assigns do
      %{current_scope: %__MODULE__{} = scope} -> scope
      %{current_user: user} -> for_user(user)
      _no_identity -> for_user(nil)
    end
  end

  def signed_in?(%__MODULE__{user: %User{}}), do: true
  def signed_in?(%__MODULE__{}), do: false
end
