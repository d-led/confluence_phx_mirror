defmodule ConfluencePhxMirror.Desktop.SpacesTest do
  @moduledoc """
  The space list, and which failure the screen reports when a fetch goes wrong.

  A fetch runs in a task and answers the cache before it exits. The exit is not
  news after that: it is how a window came to say `the site could not be read
  (noproc)` — the site's own refusal had arrived, been stored, and then been
  replaced by the exit reason of the process that fetched it, which names
  nothing a person can act on.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Desktop.Spaces

  # The cache asks `Source.source/0` whether the list it holds is an answer to
  # the question in force, so every case here speaks as the source that is
  # configured rather than inventing one. `asked` is what `start_refresh/1`
  # records beside the monitor: the source the fetch went to.
  defp fetching(spaces) do
    ref = make_ref()

    :sys.replace_state(spaces, fn state ->
      %{state | task: ref, refreshing?: true, asked: Source.source()}
    end)

    ref
  end

  test "the site's refusal is what is reported, not the exit of the fetch" do
    {:ok, spaces} = start_supervised(Spaces)
    ref = fetching(spaces)

    send(spaces, {:loaded, Source.source(), {:error, :host_not_allowed}})
    send(spaces, {:DOWN, ref, :process, self(), :noproc})

    assert Spaces.list() == {:error, :host_not_allowed}
  end

  test "a fetch that answered is not made into a failure by its exit" do
    {:ok, spaces} = start_supervised(Spaces)
    ref = fetching(spaces)

    send(spaces, {:loaded, Source.source(), {:ok, [%{key: "DOCS", name: "Docs"}]}})
    send(spaces, {:DOWN, ref, :process, self(), :noproc})

    assert {:ok, [%{key: "DOCS"}]} = Spaces.list()
  end

  test "a fetch that died without answering is reported as the failure it was" do
    {:ok, spaces} = start_supervised(Spaces)
    ref = fetching(spaces)

    send(spaces, {:DOWN, ref, :process, self(), :timeout})

    assert Spaces.list() == {:error, :timeout}
  end
end
