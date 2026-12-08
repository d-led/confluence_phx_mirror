defmodule ConfluencePhxMirrorWeb.Components.DesktopNavTest do
  @moduledoc """
  Back and forward arrows, in the window and nowhere else.

  The desktop tool's window is a webview with no browser chrome, so a mirror of
  several screens had no way back except the links on the page. A deployment is
  the opposite case: the browser around it already has the same two buttons, and
  a second pair would be two controls for one thing.
  """

  use ConfluencePhxMirrorWeb.ConnCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.TestConfig

  setup do
    demo_snapshot!()
    :ok
  end

  test "a deployment draws no history arrows", %{conn: conn} do
    html = conn |> get(~p"/") |> html_response(200)

    refute html =~ ~s(id="desktop-nav")
  end

  test "the window draws back and forward", %{conn: conn} do
    TestConfig.put(:desktop_tool, true)

    html = conn |> get(~p"/") |> html_response(200)

    assert html =~ ~s(id="desktop-nav")
    assert html =~ ~s(data-nav="back")
    assert html =~ ~s(data-nav="forward")
    assert html =~ ~s(aria-label="History")
  end
end
