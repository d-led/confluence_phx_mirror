defmodule ConfluencePhxMirror.Confluence.RelabelledSource do
  @moduledoc """
  Test double standing in for Confluence *after* somebody changed page 1002's
  labels there.

  The demo snapshot gives that page two labels; this source gives it one of them
  and a new one, which is what the sync sees when a page's labels move without
  its body moving. `EditedSource` is the other half — the same page, new text,
  same labels.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.DemoSource

  @relabelled_page_id 1002
  @labels ["architecture", "release"]

  @impl true
  defdelegate name(), to: DemoSource

  @impl true
  defdelegate kind(), to: DemoSource

  @impl true
  defdelegate spaces(opts), to: DemoSource

  @impl true
  def pages(space_key, opts) do
    {:ok, pages} = DemoSource.pages(space_key, opts)

    # The listing carries the new version as well, because that is how the sync
    # hears that a page needs reading at all.
    {:ok,
     Enum.map(pages, fn page ->
       if page.id == @relabelled_page_id, do: relabel(page), else: page
     end)}
  end

  @impl true
  defdelegate comments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachment_data(attachment, opts), to: DemoSource

  @impl true
  defdelegate changed_since(since, opts), to: DemoSource

  @impl true
  def page(@relabelled_page_id, opts) do
    {:ok, page} = DemoSource.page(@relabelled_page_id, opts)
    {:ok, relabel(page)}
  end

  def page(confluence_id, opts), do: DemoSource.page(confluence_id, opts)

  defp relabel(page) do
    %{page | labels: @labels, version: %{page.version | number: page.version.number + 1}}
  end

  @doc "The labels the edited page carries upstream."
  def labels, do: @labels
end
