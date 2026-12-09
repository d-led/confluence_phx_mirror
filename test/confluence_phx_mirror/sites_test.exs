defmodule ConfluencePhxMirror.SitesTest do
  @moduledoc """
  A mirror holds one site. These tests pin the rules that keep two sites from
  ever sharing a database.
  """
  use ConfluencePhxMirror.DataCase, async: false

  alias ConfluencePhxMirror.Confluence.HttpSource
  alias ConfluencePhxMirror.Sites
  alias ConfluencePhxMirror.TestConfig

  describe "site keys" do
    test "the demo snapshot is its own site" do
      assert Sites.key_for(nil) == "demo"
      assert Sites.key_for("") == "demo"
    end

    test "a real site is named after its host" do
      assert Sites.key_for("https://dled.atlassian.net/wiki") == "dled_atlassian_net"
      assert Sites.key_for("https://dled.atlassian.net") == "dled_atlassian_net"
    end

    test "hosts that differ only by punctuation still get different databases" do
      refute Sites.key_for("https://a-b.example.com") == Sites.key_for("https://ab.example.com")
    end

    test "each site gets its own database name" do
      assert Sites.database("confluence_phx_mirror_dev", "demo") ==
               "confluence_phx_mirror_dev_demo"
    end
  end

  describe "the settings of the client in use" do
    # The two HTTP clients are configured separately and exactly one of them is
    # the site this mirror shows. Everything that asks "what does the site say"
    # — the pace, `CM_SPACES`, the row `/admin` prints — has to ask the one this
    # instance reads through: reading the Cloud client's settings while a Data
    # Center install was the source is how a Data Center mirror came to name a
    # site it was not reading.
    test "are the configured source's own, not the other client's" do
      TestConfig.put(:edition, :data_center)

      TestConfig.put(HttpSource, spaces: ["FROM-THE-CLOUD"])

      TestConfig.put(ConfluencePhxMirror.Confluence.DcHttpSource,
        spaces: ["FROM-THE-INSTALL"],
        requests_per_second: 3
      )

      assert Sites.source_config()[:spaces] == ["FROM-THE-INSTALL"]
      assert Sites.source_config()[:requests_per_second] == 3
    end
  end

  describe "site identity of a database" do
    test "the first boot records the site" do
      assert Sites.verify!() == :ok
      assert Repo.get!(ConfluencePhxMirror.Sites.Site, 1).key == "demo"
    end

    test "a database recorded as demo refuses a real site" do
      assert Sites.verify!() == :ok
      with_site("https://dled.atlassian.net/wiki")

      assert_raise RuntimeError, ~r/Refusing to mix two Confluence sites/, fn ->
        Sites.verify!()
      end
    end

    test "a database recorded as demo accepts the demo again" do
      assert Sites.verify!() == :ok
      assert Sites.verify!() == :ok
    end
  end

  describe "asking before deciding" do
    test "an empty database has no site to disagree with" do
      forget_recorded_site()

      assert Sites.check() == :unrecorded
    end

    test "the first write records the site it is written for" do
      forget_recorded_site()

      assert Sites.verify!() == :ok
      assert Repo.get!(ConfluencePhxMirror.Sites.Site, 1).key == "demo"
      assert Sites.check() == :ok
    end

    test "a database of another site is reported, with both names" do
      assert Sites.verify!() == :ok
      with_site("https://dled.atlassian.net/wiki")

      assert {:conflict, recorded, configured} = Sites.check()
      assert recorded.key == "demo"
      assert configured.key == "dled_atlassian_net"
    end
  end

  # A recorded site can outlive a test that wrote it outside the sandbox — the
  # boot check of a database somebody started by hand — so the question "what
  # does an empty catalogue answer" starts by making it empty.
  defp forget_recorded_site, do: Repo.delete_all(ConfluencePhxMirror.Sites.Site)

  # Pretends the deployment is configured for a real Confluence site.
  defp with_site(url) do
    TestConfig.put(:source, HttpSource)
    TestConfig.put(HttpSource, base_url: url)
  end
end
