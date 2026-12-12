defmodule ConfluencePhxMirror.Confluence.GroupFaultSource do
  @moduledoc """
  Test double standing in for a site whose group roster refuses to be read.

  It answers "who is in this group" per group, and the fault is chosen by the
  test through `TestConfig.put(:group_fault, fault)` — the same fault for every
  group, so what the run says is the run's own answer and not an accident of
  which group was read first.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.DemoSource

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

  @impl true
  defdelegate user_status(account_id, opts), to: DemoSource

  @impl true
  defdelegate attachments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachment_data(attachment, opts), to: DemoSource

  # Which groups one account belongs to, the direction a Cloud site answers
  # today. The demo has no answer of its own, so the double gives one — and the
  # test can name the fault instead.
  @impl true
  def groups_of_account(_account_id, _opts) do
    Application.get_env(
      :confluence_phx_mirror,
      :membership_fault,
      {:ok, ["mirrored-group"]}
    )
  end

  # The roster read the run makes when the site can page through a group.
  @impl true
  def group_members(_name, _opts) do
    Application.get_env(:confluence_phx_mirror, :group_fault, {:ok, []})
  end
end
