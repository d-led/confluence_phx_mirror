defmodule ConfluencePhxMirror.Desktop.ReaderLimitsTest do
  @moduledoc """
  The desktop tool ships without reader rate limits.

  A limit counts requests from an address, and there is one reader here: one
  local window on loopback, no sign-in, no API clients. A limit in this build
  can only ever refuse the person using the tool — a catalogue browsed quickly
  looks exactly like a burst of requests — so the three scopes ship switched
  off. `/admin/settings` can put a figure back, and the next request is measured
  against it.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Settings

  test "every reader scope is switched off" do
    assert Settings.reader_limit(:html) == 0
    assert Settings.reader_limit(:api) == 0
    assert Settings.reader_limit(:attachments) == 0
  end
end
