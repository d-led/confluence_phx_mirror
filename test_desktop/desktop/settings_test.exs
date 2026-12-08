defmodule ConfluencePhxMirror.Desktop.SettingsTest do
  @moduledoc """
  Which client a workspace reads through.

  The desktop tool talked to Cloud whatever the address said — the client was
  named once, in a function, so a person who pointed it at a Data Center install
  got Cloud's `/wiki` paths and a 404 that reads like a wrong address. The
  edition is a thing the person says, and it decides the client.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirror.Confluence.{DcHttpSource, HttpSource}
  alias ConfluencePhxMirror.Desktop.Settings

  test "a workspace that names Data Center reads through the Data Center client" do
    assert Settings.source_module("data_center") == DcHttpSource
  end

  test "a workspace that names Cloud reads through the Cloud client" do
    assert Settings.source_module("cloud") == HttpSource
  end

  # A settings file written before the choice existed has no field, and an editor
  # is a thing that can repeat a typo. Both are Cloud, which is what the tool was.
  test "an absent or unknown name is Cloud" do
    assert Settings.edition(nil) == "cloud"
    assert Settings.edition("Cloud") == "cloud"
    assert Settings.edition("data centre") == "cloud"
    assert Settings.source_module(nil) == HttpSource
  end

  # `config/runtime.exs` reads `CM_DC_TOKEN` or `CM_ATL_TOKEN` at boot and seeds
  # both clients with it. A server is that token's site. The tool is not: its
  # token belongs to the site in its own settings file, and one arriving from a
  # shell must not be sent to an address nobody stored it for.
  test "the tool sends no token the environment seeded" do
    for module <- [HttpSource, DcHttpSource],
        do: Application.put_env(:confluence_phx_mirror, module, api_token: "seeded-by-a-shell")

    on_exit(fn ->
      for module <- [HttpSource, DcHttpSource],
          do: Application.put_env(:confluence_phx_mirror, module, api_token: nil)
    end)

    Settings.forget_env_tokens()

    refute Keyword.has_key?(Application.get_env(:confluence_phx_mirror, HttpSource, []), :api_token)
    refute Keyword.has_key?(Application.get_env(:confluence_phx_mirror, DcHttpSource, []), :api_token)
  end
end
