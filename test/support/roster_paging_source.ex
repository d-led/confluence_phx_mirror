defmodule ConfluencePhxMirror.Confluence.RosterPagingSource do
  @moduledoc """
  Test double for a site that pages through a group's members instead of naming
  them all at once — the shape a large site answers with, and the one where a
  group read can fail halfway.

  The fault is chosen by the test through `TestConfig.put(:roster_fault, fault)`;
  `:ok` answers one page of members per group, so the rest of the run is real.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.{DemoContent, DemoSource}

  @impl true
  defdelegate name(), to: DemoSource

  @impl true
  defdelegate kind(), to: DemoSource

  @impl true
  defdelegate web_url(), to: DemoSource

  @impl true
  defdelegate spaces(opts), to: DemoSource

  @impl true
  defdelegate pages(space_key, opts), to: DemoSource

  @impl true
  defdelegate page(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate comments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate restrictions(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate space_permissions(space_key, opts), to: DemoSource

  # The demo names its groups in its content; a site that pages through members
  # still has to list the groups first.
  @impl true
  def groups(_opts) do
    {:ok, for({name, _members} <- DemoContent.group_members(), do: %{name: name, id: name})}
  end

  @impl true
  defdelegate user_status(account_id, opts), to: DemoSource

  @impl true
  defdelegate attachments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachment_data(attachment, opts), to: DemoSource

  @impl true
  def groups_of_account(_account_id, _opts),
    do: Application.get_env(:confluence_phx_mirror, :membership_fault, {:ok, ["mirrored-group"]})

  # Asked only when the site cannot page through a group; this one can.
  @impl true
  def group_members(_name, _opts), do: {:error, :not_supported}

  # One page, then the site stops: the run must keep what it read.
  @impl true
  def each_group_member_page(group, _opts, sink) do
    case Application.get_env(:confluence_phx_mirror, :roster_fault, :ok) do
      :ok ->
        members = [
          %{
            account_id: "roster-#{group.name}",
            display_name: "A Member",
            email: nil,
            account_status: "active"
          }
        ]

        sink.(members)
        {:ok, length(members)}

      fault ->
        fault
    end
  end
end
