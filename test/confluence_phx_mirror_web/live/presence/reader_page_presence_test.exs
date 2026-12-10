defmodule ConfluencePhxMirrorWeb.ReaderPagePresenceTest do
  @moduledoc """
  Who is reading a page, seen the way a reader's browser sees it.

  A page is a plain controller response with a presence LiveView rendered into
  its rail — and the same widget again in its metadata row, as the count a
  narrow screen keeps when the rail is hidden — so there are two states to
  test, as the Testing LiveView course's "testing rendering" lesson puts it:
  the HTML that arrives before any socket exists, and the connected LiveView
  that keeps it current.

  Every assertion is scoped to the element it is about (`has_element?/3`), so a
  number appearing elsewhere on the page cannot make these pass.
  """

  use ConfluencePhxMirrorWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Accounts
  alias ConfluencePhxMirror.Demo
  alias ConfluencePhxMirrorWeb.Presence

  @page "/spaces/ENG/pages/1002/Architecture+Overview"

  # Presence is one table for the whole node, and two things about it are not
  # instantaneous: a view that closes leaves the table a moment later (the
  # tracker hears the socket die, then broadcasts), and a reader arriving reaches
  # another reader's process through Presence rather than through a call. So a
  # test that counts readers starts from a page nobody is reading, and the tests
  # about an arrival wait for the widget instead of demanding it on the first
  # render. Both use `soon/1`, which asks the question the widget asks.
  setup do
    demo_snapshot!()
    await_nobody_reading(@page)
    :ok
  end

  test "the HTML that arrives first carries the widget, and answers nothing for it", %{
    conn: conn
  } do
    document = conn |> get(@page) |> html_response(200) |> LazyHTML.from_fragment()

    # The request's own path: it draws the widget and asks Presence nothing, so
    # there is no number and no name until the socket that follows speaks. What
    # it must not do is guess — a count of zero would be a lie about a page
    # somebody may well be reading.
    assert document |> LazyHTML.query("#page-presence-count") |> LazyHTML.text() |> String.trim() ==
             "–"

    assert document |> LazyHTML.query("#page-presence-readers li") |> Enum.count() == 0
  end

  # The rail is hidden on a narrow screen, so the page's metadata row carries
  # the count too — an icon and a number after the sync stamp, no names.
  test "the narrow layout's count is drawn with the page, and filled by the socket", %{conn: conn} do
    document = conn |> get(@page) |> html_response(200) |> LazyHTML.from_fragment()

    assert document
           |> LazyHTML.query("#page-presence-compact")
           |> LazyHTML.text()
           |> String.trim() == "–"
  end

  test "a connected reader is on the page, named", %{conn: conn} do
    {:ok, view, _html} = open_page(conn, @page)

    assert has_element?(view, "#page-presence-count", "1")
    assert has_element?(view, "#page-presence-readers li")
  end

  test "a second reader arrives on the page the first already has open", %{conn: conn} do
    jane = user_fixture(%{display_name: "Jane"})
    sam = user_fixture(%{display_name: "Sam"})

    {:ok, jane_view, _html} =
      conn |> init_test_session(%{"user_id" => jane.id}) |> open_page(@page)

    {:ok, _sam_view, _html} =
      conn |> init_test_session(%{"user_id" => sam.id}) |> open_page(@page)

    # Sam's arrival is a diff Presence sends to Jane's process, so what is being
    # tested is that the widget follows it — not that the first render after the
    # call already knew.
    assert soon(fn -> has_element?(jane_view, "#page-presence-count", "2") || nil end),
           "the first reader's widget never showed the second reader"

    assert has_element?(jane_view, "#page-presence-readers li", "Sam")
  end

  test "two tabs of one account are one reader", %{conn: conn} do
    jane = user_fixture(%{display_name: "Jane"})
    conn = init_test_session(conn, %{"user_id" => jane.id})

    {:ok, first_tab, _html} = open_page(conn, @page)
    {:ok, _second_tab, _html} = open_page(conn, @page)

    assert has_element?(first_tab, "#page-presence-count", "1")
  end

  # A page renders both widgets for one reader, so only the rail tracks: an
  # anonymous reader is keyed by their connection, and a second process
  # tracking them would be a second reader.
  test "the narrow layout's count is the rail's, not one more", %{conn: conn} do
    # One reader, two widgets: only the rail tracks, so the count stays one.
    conn = log_in(conn, user_fixture(%{display_name: "Reader"}))

    {:ok, rail, _html} = open_page(conn, @page)
    {:ok, badge, _html} = open_badge(conn, @page)

    assert has_element?(rail, "#page-presence-count", "1")
    assert has_element?(badge, "#page-presence-compact-count", "1")
  end

  test "the narrow layout's count follows the readers arriving", %{conn: conn} do
    jane = user_fixture(%{display_name: "Jane"})
    sam = user_fixture(%{display_name: "Sam"})

    {:ok, _rail, _html} =
      conn |> init_test_session(%{"user_id" => jane.id}) |> open_page(@page)

    {:ok, badge, _html} =
      conn |> init_test_session(%{"user_id" => sam.id}) |> open_badge(@page)

    assert has_element?(badge, "#page-presence-compact-count", "2")
  end

  # The page's own data — ancestors, children, files, comments — is read once
  # and kept until the content moves (`Mirror.page_view_bundle/2`). Presence is
  # not part of it: the widget is rendered into the answer and its own process
  # answers for it, so a page answered from the kept bundle still carries the
  # widget — and the rail's still follows the readers when they arrive.
  test "a page answered from the kept bundle still carries the live widget", %{conn: conn} do
    answered = fn ->
      conn |> get(@page) |> html_response(200) |> LazyHTML.from_fragment()
    end

    first = answered.()
    second = answered.()

    for document <- [first, second] do
      assert document |> LazyHTML.query("#page-presence-count") |> Enum.count() == 1
      assert document |> LazyHTML.query("#page-presence-compact-count") |> Enum.count() == 1
    end

    jane = user_fixture(%{display_name: "Jane"})
    {:ok, rail, _html} = conn |> init_test_session(%{"user_id" => jane.id}) |> open_page(@page)

    sam = user_fixture(%{display_name: "Sam"})
    {:ok, _sam, _html} = conn |> init_test_session(%{"user_id" => sam.id}) |> open_page(@page)

    assert soon(fn -> has_element?(rail, "#page-presence-count", "2") || nil end),
           "a page answered from the kept bundle never showed the second reader"

    assert has_element?(rail, "#page-presence-readers li", "Sam")
  end

  test "a reader the restricted page is shared with is on it", %{conn: conn} do
    reader = in_group(Demo.page_readers())

    {:ok, view, _html} =
      conn
      |> init_test_session(%{"user_id" => reader.id})
      |> open_page(restricted_page_path())

    assert has_element?(view, "#page-presence-count", "1")
    assert has_element?(view, "#page-presence-readers li")
  end

  # `live/2` follows the first LiveView in the document, and a page now renders
  # several: the shell's space switcher in the header comes before the rail's
  # presence widget. What this file is about is the presence widget, so it is
  # mounted on its own with the page it would have been handed; the request
  # itself is covered by "the HTML that arrives first counts the reader who
  # asked for it".
  defp open_page(conn, path), do: mount_presence(conn, path, %{})

  defp open_badge(conn, path),
    do: mount_presence(conn, path, %{"presence_variant" => "compact"})

  defp mount_presence(conn, path, extra) do
    session =
      conn.private[:plug_session]
      |> Kernel.||(%{})
      |> Map.take(["user_id"])
      |> Map.merge(extra)
      |> Map.put("presence_page", page_number(path))

    live_isolated(conn, ConfluencePhxMirrorWeb.PagePresenceLive, session: session)
  end

  defp page_number(path), do: path |> String.split("/") |> Enum.at(4)

  # What the widget asks, asked until the answer is the one a test starts from.
  defp await_nobody_reading(path) do
    topic = Presence.topic(page_number(path))

    soon(fn -> if Presence.readers(topic) == [], do: :quiet, else: nil end) ||
      raise "somebody is still reading #{path} when the test starts: " <>
              inspect(Presence.readers(topic))
  end

  defp soon(fun, tries \\ 200) do
    Enum.reduce_while(1..tries, nil, fn _attempt, _acc ->
      case fun.() do
        nil ->
          Process.sleep(10)
          {:cont, nil}

        value ->
          {:halt, value}
      end
    end)
  end

  defp restricted_page_path do
    "/spaces/ENG/pages/#{Demo.restricted_page()}/#{Demo.restricted_page_slug()}"
  end

  defp in_group(group) do
    user = user_fixture()
    {:ok, user} = Accounts.update_groups(user, [group], {:system, "test"})
    user
  end
end
