defmodule ConfluencePhxMirror.Desktop.Web.PageTest do
  @moduledoc """
  The spaces screen's one decision: what a press will do.

  The list used to carry a submit button per row, which on a site with a
  thousand spaces is a person pressing a thousand times. It is one form now,
  and the selection is what it means — nothing ticked takes the list the filter
  shows, anything ticked takes exactly that. Both halves are markup, so they are
  tested as markup rather than through a running server.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Desktop.Web.Page

  defp spaces do
    [%{key: "ENG", name: "Engineering"}, %{key: "PROD", name: "Product"}]
  end

  test "the connection form asks which edition, and keeps the answer it was given" do
    html = Page.setup(%{edition: "data_center"})

    assert html =~ ~s(<select name="edition")
    assert html =~ ~s(<option value="data_center" selected)
    refute html =~ ~s(<option value="cloud" selected)

    # A refused submission comes back with what was chosen, like the other fields.
    assert Page.setup(%{edition: "cloud"}) =~ ~s(<option value="cloud" selected)
  end

  test "the pace is a small number and a unit, on one line" do
    html = Page.setup(%{})

    assert html =~ ~s(<span class="pace">)
    assert html =~ ~s(name="rate_requests" type="number" min="1" max="999999999")
    assert html =~ ~s(name="rate_per")
    assert html =~ ">per<"

    for unit <- ~w(second minute hour) do
      assert html =~ ~s(<option value="#{unit}")
    end

    # Asked of a Data Center connection only: a Cloud site has limits of its own.
    assert html =~ ~s(<label data-edition="data_center">)
  end

  test "the fields follow the way of signing in, and the edition" do
    html = Page.setup(%{auth_mode: "client_credentials", edition: "data_center"})

    # Client credentials is the only way that asks for a token URL, a client id
    # and a scope; the account e-mail is Cloud's alone.
    assert html =~ ~s(<label data-auth="client_credentials">)
    assert html =~ ~s(<label data-auth="token" data-edition="cloud">)

    # One secret field, labelled for the way it is used.
    assert html =~ ~s(<span data-auth="token">API token</span>)
    assert html =~ ~s(<span data-auth="client_credentials">Client secret</span>)
    assert html =~ ~s(<span data-auth="cookie">Session cookie</span>)

    # And it follows the choice as it is made, without a submit.
    assert html =~ "auth.addEventListener(\"change\", apply)"
    assert html =~ "label[hidden]"
  end

  # An application signs in as itself, wherever its tokens come from: the form
  # asks for the issuer and the client's own details, and names no provider.
  # Entra ID, Google, Keycloak, Okta and Auth0 differ in the address and nothing
  # else, and the endpoint is discovered from what the issuer publishes.
  test "an application's fields name no provider, and ask for the issuer" do
    html = Page.setup(%{auth_mode: "client_credentials", edition: "data_center"})

    assert html =~ ~s(<label data-auth="client_credentials">)
    assert html =~ ~s(name="issuer")
    assert html =~ "openid-configuration"
    assert html =~ ~s(name="client_id")
    assert html =~ ~s(name="scope")

    # Neither a vendor's endpoint nor a vendor's scope is in the page.
    refute html =~ "login.microsoftonline.com"
    refute html =~ "/.default"
  end

  test "every row starts its own space, with no second place to decide it" do
    html = Page.spaces(spaces(), %{}, %{matching: 2})

    # The control and the thing it starts are one form: what the row posts is
    # the space the row is about. A checkbox that reached one form, was counted
    # by a script and submitted to another was how "Mirror 4 spaces" mirrored
    # one.
    assert html =~ ~s(name="space" value="ENG">)
    assert html =~ ~s(name="space" value="PROD">)
    refute html =~ "type=\"checkbox\""
    refute html =~ "form=\"selection\""
  end

  test "the whole-list button counts the list the server drew" do
    html = Page.spaces(spaces(), %{}, %{matching: 2})

    assert html =~ "Mirror all 2 spaces"

    one = Page.spaces([%{key: "ENG", name: "Engineering"}], %{}, %{matching: 1})
    assert one =~ "Mirror all 1 space"
  end

  test "nothing on the screen is counted in the browser" do
    # A number in the script over a decision on the server is the bug this
    # screen lost twice: the count said four and the run took one.
    script = Page.script()

    refute script =~ "data-count"
    refute script =~ "querySelectorAll(\"ul.spaces > li\")"
    assert script =~ "data-run"
  end

  test "the filter is a plain form the server answers" do
    html = Page.spaces(spaces(), %{}, %{matching: 2})

    assert html =~ ~s(method="get" action="/__tool/spaces")
    assert html =~ ~s(name="q")
  end

  test "every row has the same cells, so the press is in the same place on each" do
    html = Page.spaces(spaces(), %{"ENG" => 3}, %{matching: 2, working: MapSet.new(["PROD"])})

    # ENG has an extra control (Read, and its count) and PROD has Stop. The press
    # is still the second cell of its row, because the cells hold their width
    # whether or not something is in them.
    assert html =~ "grid-template-columns: minmax(0, 1fr) 6.5rem 4.5rem 5rem 5.5rem"

    rows = html |> String.split(~s(<li data-search=)) |> Enum.drop(1)
    assert length(rows) == 2
    assert Enum.all?(rows, &(&1 =~ ~s(action="/__tool/mirror")))
  end

  test "the screen does not redraw itself while a person is aiming at it" do
    # A page that reloads when a run ends moves every button under the hand that
    # was about to press one.
    refute Page.script() =~ "location.reload"
  end

  # A forced re-read exists on this screen, and it is a second reading of the
  # press that is already there — never a button of its own in a cell of its own.
  # Two presses side by side on every row asks a person which they meant; a caret
  # the width of a glyph does not, and costs no layout.
  test "each press carries its heavier reading behind a caret, at no extra width" do
    html = Page.spaces(spaces(), %{}, %{matching: 2})

    rows = html |> String.split(~s(<li data-search=)) |> Enum.drop(1)
    assert length(rows) == 2

    assert Enum.all?(rows, fn row ->
             # One split per row: the press, and the caret sharing its cell.
             length(String.split(row, ~s(<span class="split">))) == 2 and
               String.contains?(row, ~s(<details class="more">)) and
               String.contains?(row, ~s(<input type="hidden" name="force" value="1">))
           end)

    # The list's own press is the same control, so the two cannot drift.
    assert html =~ "Mirror all 2 spaces"
    assert html =~ "Re-read all 2 spaces"

    # And the width the rows are laid out on is untouched: the caret lives inside
    # the press's cell rather than in a column of its own.
    assert html =~ "grid-template-columns: minmax(0, 1fr) 6.5rem 4.5rem 5rem 5.5rem"
  end

  test "a space with something in the queue can be stopped on its own row" do
    html = Page.spaces(spaces(), %{}, %{matching: 2, working: MapSet.new(["ENG"])})

    assert html =~ ~s(action="/__tool/stop")
    assert html =~ ~s(name="space" value="ENG">)

    # Only the space that is working: a Stop beside an idle one stops nothing.
    assert length(String.split(html, ~s(action="/__tool/stop"))) == 2
  end

  test "every settled run state leads to the sync log, not to a dead end" do
    for status <- [
          %{state: :done, label: "ENG", done: 5, queued: 0, calls: 0},
          %{state: :cancelled, label: "ENG", done: 5, queued: 0, calls: 0},
          %{state: :error, label: "ENG", done: 0, queued: 0, calls: 0, error: :timeout},
          %{state: :idle, label: nil, done: 0, queued: 0, calls: 0}
        ] do
      html = Page.mirror(status)

      assert html =~ ~s(href="/admin/jobs"), "no sync log for #{inspect(status.state)}"
      assert html =~ "sync log"
      assert html =~ ~s(href="/admin")
    end
  end

  test "a run in flight leads to the mirror, and says how to add more" do
    run = %{state: :running, label: "ENG", done: 12, queued: 0, calls: 40}
    html = Page.spaces(spaces(), %{}, %{matching: 2, run: run})

    # The way into the mirror, and the way to the run, are on the screen in both
    # states — a press never takes a person there by itself.
    assert html =~ "Open the mirror"
    assert html =~ ~s(href="/__tool/mirror")

    # Choosing more must not vanish while a run is going, which is what it did:
    # the picker was drawn only when the tool was idle, so the button was simply
    # gone and nothing said why. It is here, in the same place as always — the
    # screen keeps one shape, so a press never moves what is under the hand.
    # One word on that button in both states: a button whose label changes
    # between "Mirror" and "Queue" is a button a person has to re-read.
    assert html =~ ~s(<div id="all">)
    assert html =~ "Mirror all 2 spaces"
  end

  test "the way to choose more spaces is never withheld" do
    run = %{state: :running, label: "ENG", done: 12, queued: 0, calls: 40}
    queued = %{state: :queued, label: "ENG", done: 0, queued: 0, calls: 0}

    for meta <- [
          %{matching: 2},
          %{matching: 2, run: run},
          %{matching: 2, run: queued},
          %{matching: 2, loading: true}
        ] do
      html = Page.spaces(spaces(), %{}, meta)
      assert html =~ ~s(id="all"), "no picker for #{inspect(meta)}"
    end
  end

  test "a screen whose controls are disabled says why above them" do
    html =
      Page.spaces(spaces(), %{}, %{
        matching: 2,
        loading: true,
        status: "Asking the site for its space list again…"
      })

    # Above the list, because a reason printed after a thousand rows is a reason
    # nobody reads.
    [above, _list] = String.split(html, ~s(<ul class="spaces">), parts: 2)
    assert above =~ "Asking the site for its space list again"
  end

  test "the running screen leads to the mirror too" do
    html = Page.mirror(%{state: :running, label: "ENG", done: 12, queued: 0, calls: 40})

    assert html =~ "Continue to the mirror"
    assert html =~ "Stop mirroring"
  end

  test "the screen is the whole list, so typing reaches every space" do
    html = Page.spaces(spaces(), %{}, %{matching: 2})

    # Nothing is held back for Enter to find: the server hands over every space
    # it holds and the browser filters them as you type. The count on the button
    # is then the count of what is on screen, which is the point of one search
    # rather than a client filter over the first page of a server filter.
    refute html =~ "Showing"
    refute html =~ "Narrow the filter"
  end

  test "a finished run offers the way back to the spaces" do
    html = Page.mirror(%{state: :done, label: "ENG", done: 12, queued: 0})

    assert html =~ ~s(href="/__tool/spaces")
    assert html =~ "Choose more spaces"
  end
end
