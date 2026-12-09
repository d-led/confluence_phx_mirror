defmodule ConfluencePhxMirror.Desktop.Web.ResyncTest do
  @moduledoc """
  The window's person can have a space read again, and the press is the one the
  mirror already draws.

  A window has no sign-in, and `config/desktop.exs` makes its reader an
  administrator (`Plugs.AutoAdmin`), so the space's own *Re-read* control is the
  tool's forced resync too: the same press, the same job, one place to keep
  right. Nothing was added to the tool's own screens for it — a spaces screen
  with a second, differently-worded press on every row asks a person which of the
  two buttons they meant.

  What the press *carries* is pinned where it is decided: `SpaceResyncTest` takes
  the form and reads the job it queues (`"force" => true`), and `SyncTest` reads
  what a forced read does to a page whose version stands still. This case is the
  window's half — that the control is offered to the reader a window has.
  """

  use ExUnit.Case, async: false

  import Plug.Test

  alias ConfluencePhxMirror.Audit
  alias ConfluencePhxMirror.Desktop
  alias ConfluencePhxMirror.Desktop.Web.Dispatch
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SpaceScope

  @site "https://demo.invalid"

  setup do
    home = Path.join(System.tmp_dir!(), "cm-resync-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    previous =
      for key <- [:workspace_home, :desktop_credentials, :source],
          do: {key, Application.get_env(:confluence_phx_mirror, key)}

    # A workspace that is connected — a press is refused on one that is not — and
    # whose spaces come from the bundled sample, so nothing here reads a site.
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
    Application.put_env(:confluence_phx_mirror, :source, ConfluencePhxMirror.Confluence.DemoSource)

    on_exit(fn ->
      Application.stop(:confluence_phx_mirror)
      for {key, value} <- previous, do: restore(key, value)
      File.rm_rf!(home)
    end)

    {:ok, _apps} = Application.ensure_all_started(:confluence_phx_mirror)

    # Boot reads whatever source the saved connection named; this case is about
    # the press, so the sample is put back once the workspace has spoken.
    Application.put_env(:confluence_phx_mirror, :source, ConfluencePhxMirror.Confluence.DemoSource)

    # The tool refuses a run that names no space, and a space's screen is about a
    # space this workspace holds: one is named and the sample is mirrored, so the
    # screen the window serves has something to be about.
    {:ok, _cycle} = SpaceScope.add("ENG", Audit.system_actor())
    {:ok, _run} = Sync.run(:snapshot)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:confluence_phx_mirror, key)
  defp restore(key, value), do: Application.put_env(:confluence_phx_mirror, key, value)

  test "the space's screen offers the re-read to the window's reader" do
    served = Dispatch.call(conn(:get, "/spaces/ENG"), [])

    assert served.status == 200

    body = IO.iodata_to_binary(served.resp_body)

    # One press, two readings: the button copies what changed, and the forced
    # re-read is the panel's own submit address.
    assert body =~ ~s(action="/spaces/ENG/sync")
    assert body =~ "Sync space"
    assert body =~ ~s(formaction="/spaces/ENG/resync")
    assert body =~ "Force full space re-sync"
  end
end
