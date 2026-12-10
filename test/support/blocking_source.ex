defmodule ConfluencePhxMirror.Confluence.BlockingSource do
  @moduledoc """
  A source whose space listing waits to be told it may go on.

  A run that stays in flight for as long as a test needs it to: long enough to
  ask for a second run, to stop this one, or to kill the process that asked for
  it and see what the lease does.
  """

  @behaviour ConfluencePhxMirror.Confluence.Source

  alias ConfluencePhxMirror.Confluence.DemoSource

  @impl true
  defdelegate name(), to: DemoSource

  @impl true
  defdelegate kind(), to: DemoSource

  @impl true
  def spaces(_opts) do
    send(:lease_test_listener, {:slow_source_asked, nil})

    receive do
      :carry_on -> :ok
    after
      5_000 -> :ok
    end

    {:ok, []}
  end

  @impl true
  defdelegate pages(space_key, opts), to: DemoSource

  @impl true
  defdelegate page(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate comments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachments(confluence_id, opts), to: DemoSource

  @impl true
  defdelegate attachment_data(attachment, opts), to: DemoSource

  @impl true
  defdelegate changed_since(since, opts), to: DemoSource
end
