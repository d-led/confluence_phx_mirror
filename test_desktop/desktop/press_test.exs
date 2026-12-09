defmodule ConfluencePhxMirror.Desktop.PressTest do
  @moduledoc """
  What a press on the spaces screen actually queues, through the router the
  window calls.

  Twice this screen queued one space while its button counted four: once because
  the count was a script's and the run's set was the workspace's, and once because
  a selection had to reach one form by attribute and be counted by another. The
  guard is an end-to-end one — post the form the screen draws and read the queue —
  because every version of the bug was invisible to a unit test of either half.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Plug.Conn, only: [get_resp_header: 2, put_req_header: 3]
  import Plug.Test

  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Confluence.Source
  alias ConfluencePhxMirror.Desktop
  alias ConfluencePhxMirror.Desktop.Web.Dispatch
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Sync.SpaceScope
  alias Oban.Job

  @site "https://demo.invalid"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-press-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous =
      for key <- [:workspace_home, :desktop_credentials, :source],
          do: {key, Application.get_env(:confluence_phx_mirror, key)}

    # A workspace that is connected — the press is refused on one that is not —
    # and one whose spaces come from the bundled sample, so no case here reads a
    # site.
    File.write!(
      Path.join(home, "settings.json"),
      JSON.encode_to_iodata!(%{"site" => @site, "edition" => "cloud"})
    )

    ConfluencePhxMirror.Desktop.Credentials.Memory.put(
      ConfluencePhxMirror.Desktop.Settings.account(@site),
      "a-token"
    )

    Application.put_env(:confluence_phx_mirror, :workspace_home, home)
    Application.put_env(:confluence_phx_mirror, :desktop_credentials, Desktop.Credentials.Memory)

    # The bundled sample, said out loud: another case in this suite leaves a live
    # source in the environment, and this one is about the press, not the site.
    Application.put_env(
      :confluence_phx_mirror,
      :source,
      ConfluencePhxMirror.Confluence.DemoSource
    )

    on_exit(fn ->
      Application.stop(:confluence_phx_mirror)
      for {key, value} <- previous, do: restore(key, value)
      File.rm_rf!(home)
    end)

    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)

    # The sample's spaces, and the list fetched from it: the tool's own boot reads
    # whatever source the connection named, and this case is about the press.
    Application.put_env(
      :confluence_phx_mirror,
      :source,
      ConfluencePhxMirror.Confluence.DemoSource
    )

    ConfluencePhxMirror.Desktop.Spaces.refresh()
    wait_for_list()

    :ok
  end

  # Boot already asked the source the connection named; this asks the sample once
  # that fetch has settled, and waits for the answer the screens read.
  defp wait_for_list(attempts \\ 100) do
    spaces = ConfluencePhxMirror.Desktop.Spaces

    case {spaces.state().refreshing?, spaces.list()} do
      {false, {:ok, _spaces}} ->
        :ok

      {false, _loading_or_refused} when attempts > 0 ->
        spaces.refresh()
        Process.sleep(20)
        wait_for_list(attempts - 1)

      {true, _} when attempts > 0 ->
        Process.sleep(20)
        wait_for_list(attempts - 1)

      {_refreshing, other} ->
        raise "the sample's space list never arrived: #{inspect(other)}"
    end
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  # The list the screen draws, which is what the button's number is counted from.
  defp listed do
    {:ok, spaces} = ConfluencePhxMirror.Desktop.Spaces.list()
    spaces
  end

  # What the site answered, as the cache holds it — about the place this
  # workspace is configured for. A Data Center install keeps the case a space was
  # created with — `ds` — and its routes are case-sensitive, so the tool cannot
  # upper-case it away.
  defp site_lists(spaces) do
    place = {Source.source(), ConfluencePhxMirror.Desktop.Settings.site()}
    send(ConfluencePhxMirror.Desktop.Spaces, {:loaded, place, {:ok, spaces}})
    _ = :sys.get_state(ConfluencePhxMirror.Desktop.Spaces)
  end

  defp post(path, params) do
    Dispatch.call(
      conn(:post, path, URI.encode_query(params))
      |> put_req_header("content-type", "application/x-www-form-urlencoded"),
      []
    )
  end

  # One job already in the queue, as a press an hour ago would have left it:
  # what these cases are about is what a press *adds* to the queue, not what the
  # mirror does with it. The suite's queue performs nothing (`test_helper.exs`),
  # so an inserted job stays where this test put it.
  defp queue(space_key) do
    {:ok, _job} =
      %{space_key: space_key, trigger: "a test"}
      |> ConfluencePhxMirror.Sync.SpaceWorker.new()
      |> Oban.insert()
  end

  # The queue as a person would read it: the jobs still waiting to be performed.
  defp queued do
    Repo.all(
      from j in Job,
        where:
          j.worker == ^inspect(ConfluencePhxMirror.Sync.SpaceWorker) and
            j.state in ~w(available scheduled retryable executing),
        select: j.args
    )
  end

  test "the whole-list press queues every space the screen listed" do
    spaces = listed()

    assert length(spaces) > 1,
           "the sample has to have more than one space for this to mean anything"

    conn = post("/__tool/mirror", [{"q", ""}])

    assert conn.status in [302, 303]

    assert Enum.map(queued(), & &1["space_key"]) |> Enum.sort() ==
             Enum.map(spaces, & &1.key) |> Enum.sort()
  end

  test "a press queues the spaces that are not already in the queue" do
    [first, second | _rest] = listed()

    # One of them is already waiting — a press at a queue that holds it must add
    # the rest, not refuse the whole press: the mirror reads one space at a time,
    # so this is the ordinary way to add to the queue.
    queue(first.key)

    post("/__tool/mirror", [{"space", first.key}, {"space", second.key}])

    assert queued() |> Enum.map(& &1["space_key"]) |> Enum.sort() ==
             Enum.sort([first.key, second.key])
  end

  test "a press whose spaces are all queued says so, and adds nothing" do
    [first | _rest] = listed()
    queue(first.key)

    conn = post("/__tool/mirror", [{"space", first.key}])

    # Answered on the screen the press came from, as a line under the button —
    # not a page of its own, which reads as a different screen and an alarm.
    assert conn.status == 303
    assert get_resp_header(conn, "location") == ["/__tool/spaces?notice=already_queued"]
    assert queued() |> Enum.map(& &1["space_key"]) == [first.key]
  end

  test "one row's press queues that row's space, and makes it part of this workspace" do
    key = listed() |> hd() |> Map.fetch!(:key)

    post("/__tool/mirror", [{"space", key}])

    assert queued() |> Enum.map(& &1["space_key"]) == [key]
    assert key in SpaceScope.added()
  end

  # The caret beside a press. Same spaces, same queue — and a job that says it
  # was read on request, which is what makes `Sync` re-read a page whose version
  # stands still (`SyncTest`).
  test "the caret beside a press queues the same space, read on request" do
    key = listed() |> hd() |> Map.fetch!(:key)

    post("/__tool/mirror", [{"space", key}, {"force", "1"}])

    assert [args] = queued()
    assert args == %{"space_key" => key, "trigger" => "the desktop tool", "force" => true}
  end

  test "an ordinary press says nothing about force" do
    key = listed() |> hd() |> Map.fetch!(:key)

    post("/__tool/mirror", [{"space", key}])

    assert [args] = queued()
    refute Map.has_key?(args, "force")
  end

  # The whole-list caret: every space the screen listed, read again.
  test "the caret beside the whole-list press forces every space it counts" do
    spaces = listed()

    post("/__tool/mirror", [{"q", ""}, {"force", "1"}])

    assert queued() |> Enum.map(& &1["space_key"]) |> Enum.sort() ==
             spaces |> Enum.map(& &1.key) |> Enum.sort()

    assert Enum.all?(queued(), &(&1["force"] == true))
  end

  # The button counts what the site lists and the run takes what the workspace
  # chose, so the two spellings of one key have to be the same space. Comparing
  # them as strings queued three of the four a person had chosen, and said four.
  #
  # The job carries the mirror's spelling (`DS`), not the site's (`ds`): one
  # space queued under two spellings would be two jobs for it, and the site's
  # spelling is read off the row when the run asks it for pages.
  test "the whole-list press queues a space the site spells in its own case" do
    {:ok, _cycle} = SpaceScope.add("ds", Audit.system_actor())
    site_lists([%{key: "ds", name: "Design System", type: "global"}])

    post("/__tool/mirror", [{"q", ""}])

    assert queued() |> Enum.map(& &1["space_key"]) == ["DS"]
  end
end
