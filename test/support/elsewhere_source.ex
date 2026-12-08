defmodule ConfluencePhxMirror.Confluence.ElsewhereSource do
  @moduledoc """
  Test double standing in for *the same wiki reached at another address*.

  A workspace can be pointed at a different address of one site — a reverse
  proxy renamed, a Data Center install standing in for the Cloud site it was
  restored from, a mirror moved from a host name to a port. Every page's own
  version is then unchanged while the address of the original is not, which is
  the case that left "View original" pointing at a site nobody mirrors any more.

  It serves the demo snapshot with the origin of every link it publishes
  replaced, which is exactly what the site would answer at that address.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.DemoSource

  @origin "http://localhost:8090"

  # The address the demo snapshot publishes its links at.
  @demo_origin "https://demo.atlassian.net"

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
    {:ok, Enum.map(dtos, &elsewhere/1)}
  end

  @impl true
  def pages(space_key, opts) do
    {:ok, dtos} = DemoSource.pages(space_key, opts)
    {:ok, Enum.map(dtos, &elsewhere/1)}
  end

  @impl true
  def page(confluence_id, opts) do
    {:ok, dto} = DemoSource.page(confluence_id, opts)
    {:ok, elsewhere(dto)}
  end

  @impl true
  def comments(confluence_id, opts) do
    {:ok, dtos} = DemoSource.comments(confluence_id, opts)
    {:ok, Enum.map(dtos, &elsewhere/1)}
  end

  @impl true
  def changed_since(since, opts) do
    {:ok, dtos} = DemoSource.changed_since(since, opts)
    {:ok, Enum.map(dtos, &elsewhere/1)}
  end

  @doc "The address this copy of the wiki answers at."
  def origin, do: @origin

  # Only the origin moves: a path (`/wiki/spaces/ENG`) is the site's own, and the
  # new address serves the same one.
  defp elsewhere(%{url: url} = dto) when is_binary(url) do
    Map.put(dto, :url, String.replace_prefix(url, @demo_origin, @origin))
  end

  defp elsewhere(dto), do: dto
end
