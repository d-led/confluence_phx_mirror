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
  alias ConfluencePhxMirror.Desktop.{Health, Settings, Spaces}

  # What a listing is about: the source, and the site it answered for. The cache
  # asks this of the tool whether the list it holds is an answer to the question
  # in force, so every case here speaks as the configured place rather than
  # inventing one.
  defp here, do: {Source.source(), Settings.site()}

  # The same source, answering about a site this workspace is not pointed at —
  # which is what every Cloud mirror has in common with another.
  defp elsewhere, do: {Source.source(), "https://the-site-before.example"}

  # `asked` is what `start_refresh/1` records beside the monitor: the place the
  # fetch went to.
  defp fetching(spaces) do
    ref = make_ref()

    :sys.replace_state(spaces, fn state ->
      %{state | task: ref, refreshing?: true, asked: here()}
    end)

    ref
  end

  test "the site's refusal is what is reported, not the exit of the fetch" do
    {:ok, spaces} = start_supervised(Spaces)
    ref = fetching(spaces)

    send(spaces, {:loaded, here(), {:error, :host_not_allowed}})
    send(spaces, {:DOWN, ref, :process, self(), :noproc})

    assert Spaces.list() == {:error, :host_not_allowed}
  end

  test "a fetch that answered is not made into a failure by its exit" do
    {:ok, spaces} = start_supervised(Spaces)
    ref = fetching(spaces)

    send(spaces, {:loaded, here(), {:ok, [%{key: "DOCS", name: "Docs"}]}})
    send(spaces, {:DOWN, ref, :process, self(), :noproc})

    assert {:ok, [%{key: "DOCS"}]} = Spaces.list()
  end

  test "a fetch that died without answering is reported as the failure it was" do
    {:ok, spaces} = start_supervised(Spaces)
    ref = fetching(spaces)

    send(spaces, {:DOWN, ref, :process, self(), :timeout})

    assert Spaces.list() == {:error, :timeout}
  end

  test "another site's list is not an answer about this one" do
    {:ok, spaces} = start_supervised(Spaces)

    send(spaces, {:loaded, elsewhere(), {:ok, [%{key: "OLD"}]}})

    assert Spaces.list() == :loading
    assert %{loaded?: false, count: 0} = Spaces.state()
  end

  test "a personal space somebody had elsewhere is not somebody's here" do
    {:ok, spaces} = start_supervised(Spaces)

    send(spaces, {:loaded, elsewhere(), {:ok, [%{key: "~OLD"}]}})

    refute Spaces.personal?("~OLD")
  end

  # One record of what the site said, read by every screen — so it belongs to
  # the site in force. A fetch that was still in flight when somebody switched
  # workspaces answered about the site they left, and its refusal was reported
  # over a site that had said nothing.
  test "a refusal from the site somebody left is not recorded against this one" do
    {:ok, spaces} = start_supervised(Spaces)
    Health.clear()
    on_exit(&Health.clear/0)

    send(spaces, {:loaded, elsewhere(), {:error, {:unauthorized, "no"}}})

    assert Health.auth_refused_status() == nil
  end

  test "an answer from the site somebody left does not clear this one's refusal" do
    {:ok, spaces} = start_supervised(Spaces)
    Health.clear()
    on_exit(&Health.clear/0)

    Health.auth_refused({:unauthorized, "no"})
    send(spaces, {:loaded, elsewhere(), {:ok, [%{key: "OLD"}]}})

    assert Health.auth_refused_status().status == 401
  end
end
