defmodule ConfluencePhxMirror.Confluence.NoAddressSource do
  @moduledoc """
  Test double standing in for a site that publishes no address for its content.

  Some sources have nowhere to send a reader — a demo snapshot with no site
  behind it, an export that was read once — and a page's address is then the
  thing the mirror does not know. It must not be read as "no address any more":
  a row that has one keeps it.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.DemoSource

  @impl true
  defdelegate name(), to: DemoSource

  @impl true
  defdelegate kind(), to: DemoSource

  @impl true
  defdelegate attachments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachment_data(attachment, opts), to: DemoSource

  @impl true
  def spaces(opts) do
    {:ok, dtos} = DemoSource.spaces(opts)
    {:ok, Enum.map(dtos, &without_address/1)}
  end

  @impl true
  def pages(space_key, opts) do
    {:ok, dtos} = DemoSource.pages(space_key, opts)
    {:ok, Enum.map(dtos, &without_address/1)}
  end

  @impl true
  def page(confluence_id, opts) do
    {:ok, dto} = DemoSource.page(confluence_id, opts)
    {:ok, without_address(dto)}
  end

  @impl true
  def comments(confluence_id, opts) do
    {:ok, dtos} = DemoSource.comments(confluence_id, opts)
    {:ok, Enum.map(dtos, &without_address/1)}
  end

  @impl true
  def changed_since(since, opts) do
    {:ok, dtos} = DemoSource.changed_since(since, opts)
    {:ok, Enum.map(dtos, &without_address/1)}
  end

  defp without_address(dto), do: Map.put(dto, :url, nil)
end
