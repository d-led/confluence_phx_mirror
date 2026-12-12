defmodule ConfluencePhxMirror.Confluence.VanishingSource do
  @moduledoc """
  Test double standing in for a site whose comment window names pages the site
  will not answer for.

  An incremental run asks "which pages have something new under them?" and then
  reads each one in full. Between those two questions a page can be deleted, a
  read can fail, and a read can die outright. None of the three may stop the run
  — and only the first is not an error, because a page that is gone has nothing
  left to mirror.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.DemoSource

  @gone 1002
  @refused 1003
  @crashed 1004

  @doc "A page the site no longer has."
  def gone, do: @gone

  @doc "A page whose read the site refuses."
  def refused, do: @refused

  @doc "A page whose read dies."
  def crashed, do: @crashed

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
  def changed_since(since, _opts) when is_struct(since, DateTime), do: {:ok, []}

  @impl true
  def touched_since(_since, _opts),
    do: {:ok, %{pages: [@gone, @refused, @crashed], space_attachments: 0}}

  @impl true
  def page(@gone, _opts), do: {:error, :not_found}
  def page(@refused, _opts), do: {:error, :refused_by_an_administrator}
  def page(@crashed, _opts), do: raise("the read died")

  def page(confluence_id, opts), do: DemoSource.page(confluence_id, opts)

  @impl true
  defdelegate comments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate restrictions(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate space_permissions(space_key, opts), to: DemoSource

  @impl true
  defdelegate group_members(group_name, opts), to: DemoSource

  @impl true
  defdelegate user_status(account_id, opts), to: DemoSource

  @impl true
  defdelegate attachments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachment_data(attachment, opts), to: DemoSource
end
