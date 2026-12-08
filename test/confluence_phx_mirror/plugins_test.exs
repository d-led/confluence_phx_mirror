defmodule ConfluencePhxMirror.PluginsTest do
  @moduledoc """
  What a deployment's scripts may change, and what a broken one costs.

  The folder is read at boot and the scripts run in order; these cases hand the
  host scripts directly, because a test that wrote a folder would be a test
  about the file system. The folder itself is covered by one case that loads a
  directory it writes.
  """

  # Serial on purpose: the loaded scripts are the node's, and the two cases that
  # read a folder change them for every test running beside them. A rendering
  # test that ran concurrently would see a fixture's scripts rewriting its page.
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Plugins
  alias ConfluencePhxMirror.TestConfig

  defp script(plugin, hook, source),
    do: %{plugin: plugin, hook: hook, path: plugin, source: source}

  describe "the html hook" do
    test "a script rewrites the page's HTML" do
      scripts = [
        script(
          "acme",
          "html",
          ~S|String.replace(html, "intranet.example.com", "wiki.example.com")|
        )
      ]

      assert Plugins.html(~s(<a href="https://intranet.example.com/x">x</a>), nil,
               scripts: scripts
             ) == ~s(<a href="https://wiki.example.com/x">x</a>)
    end

    test "scripts run in order, each seeing what the one before it left" do
      scripts = [
        script("acme", "html", ~S|String.replace(html, "one", "two")|),
        script("acme", "html", ~S|String.replace(html, "two", "three")|)
      ]

      assert Plugins.html("one", nil, scripts: scripts) == "three"
    end

    test "the page's facts are in scope under their own names" do
      scripts = [
        script(
          "acme",
          "html",
          ~S|"<span>" <> page["space_key"] <> ": " <> page["title"] <> "</span>" <> html|
        )
      ]

      assert Plugins.html("body", %{"space_key" => "DS", "title" => "Lay out"}, scripts: scripts) ==
               "<span>DS: Lay out</span>body"
    end

    test "a script that raises leaves the text as it was, and the next one still runs" do
      scripts = [
        script("broken", "html", ~S|raise "boom"|),
        script("acme", "html", ~S|String.upcase(html)|)
      ]

      assert Plugins.html("keep me", nil, scripts: scripts) == "KEEP ME"
    end

    test "a script that runs too long is cut off and the text survives" do
      scripts = [script("slow", "html", ~S|Process.sleep(500); "never"|)]

      assert Plugins.html("keep me", nil, scripts: scripts, timeout: 20) == "keep me"
    end

    test "a script cannot reach the file system" do
      scripts = [script("nosy", "html", ~S|File.cwd!()|)]

      assert Plugins.html("keep me", nil, scripts: scripts) == "keep me"
    end

    test "a script that answers with something other than text changes nothing" do
      scripts = [script("confused", "html", ":not_text")]

      assert Plugins.html("keep me", nil, scripts: scripts) == "keep me"
    end

    test "no scripts is the text itself" do
      assert Plugins.html("<p>x</p>", %{}, scripts: []) == "<p>x</p>"
    end
  end

  describe "the markdown hook" do
    test "a script rewrites the Markdown an export writes" do
      scripts = [script("acme", "markdown", ~S|String.replace(markdown, "—", "--")|)]

      assert Plugins.markdown("a — b", nil, scripts: scripts) == "a -- b"
    end
  end

  describe "the macro hook" do
    test "the first script with an opinion draws the macro" do
      scripts = [
        script(
          "acme",
          "macro",
          ~S|if macro["name"] == "drawio", do: ~s(<img src="#{macro["attrs"]["diagram"]}.png">)|
        )
      ]

      assert Plugins.macro("drawio", %{"diagram" => "flow"}, nil, scripts: scripts) ==
               ~s(<img src="flow.png">)
    end

    test "a script that names another macro declines" do
      scripts =
        [script("acme", "macro", ~S|if macro["name"] == "drawio", do: "<p>x</p>"|)]

      assert Plugins.macro("gliffy", %{}, nil, scripts: scripts) == nil
    end

    test "a failing script declines rather than breaking the page" do
      scripts = [script("broken", "macro", ~S|1 / 0|)]

      assert Plugins.macro("drawio", %{}, nil, scripts: scripts) == nil
    end
  end

  describe "what a script may call" do
    test "Floki is in scope, so a script rewrites markup as a tree rather than as text" do
      scripts = [
        script(
          "acme",
          "html",
          ~S'''
          html
          |> Floki.parse_fragment!()
          |> Floki.traverse_and_update(fn
            {"a", attrs, kids} -> {"a", [{"rel", "noopener"} | attrs], kids}
            other -> other
          end)
          |> Floki.raw_html()
          '''
        )
      ]

      assert Plugins.html(~s(<p><a href="/x">x</a></p>), nil, scripts: scripts) ==
               ~s(<p><a rel="noopener" href="/x">x</a></p>)
    end

    test "a script can find a node and read what is in it" do
      scripts = [
        script(
          "acme",
          "html",
          ~S{html <> "|table=" <> (html |> Floki.parse_fragment!() |> Floki.find("table") |> length() |> Integer.to_string())}
        )
      ]

      assert Plugins.html("<table></table>", nil, scripts: scripts) ==
               "<table></table>|table=1"
    end

    test "escaping is available for markup a script builds" do
      scripts = [
        script(
          "acme",
          "html",
          ~S{"<span>" <> Phoenix.HTML.safe_to_string(Phoenix.HTML.html_escape("<b>")) <> "</span>"}
        )
      ]

      assert Plugins.html("", nil, scripts: scripts) == "<span>&lt;b&gt;</span>"
    end

    test "the file system is still out of reach" do
      scripts = [script("nosy", "html", ~S|File.read!("/etc/passwd")|)]

      assert Plugins.html("keep me", nil, scripts: scripts) == "keep me"
    end
  end

  describe "trying a draft script" do
    test "answers the value it produced, the time it took, and the input it was given" do
      assert {:ok, %{value: result, ms: ms, stdio: ""}} =
               Plugins.preview("html", "a b", nil, ~S|String.replace(html, " ", "-")|)

      assert result == "a-b"
      assert is_integer(ms)
    end

    test "reports the failure a run would swallow" do
      assert {:error, %{message: message, type: type}} =
               Plugins.preview("html", "keep me", nil, ~S|File.cwd!()|)

      assert is_binary(message)
      assert type != nil
    end

    test "a compile error carries the compiler's own words, counted from the script's first line" do
      assert {:error, %{stdio: stdio}} = Plugins.preview("html", "keep me", nil, ~S|map[1]|)

      assert stdio =~ ~s(undefined variable "map")
      assert stdio =~ "line 1"
      refute stdio =~ "nofile"
    end

    test "reports what the script printed" do
      assert {:ok, %{stdio: stdio, value: nil}} =
               Plugins.preview("html", "x", nil, ~S|IO.puts("half way"); nil|)

      assert stdio =~ "half way"
    end

    test "a macro draft answers nil when it declines" do
      source = ~S|if macro["name"] == "drawio", do: "<p>drawn</p>"|

      assert {:ok, %{value: "<p>drawn</p>"}} =
               Plugins.preview("macro", %{"name" => "drawio", "attrs" => %{}}, nil, source)

      assert {:ok, %{value: nil}} =
               Plugins.preview("macro", %{"name" => "gliffy", "attrs" => %{}}, nil, source)
    end
  end

  describe "the version of what a page becomes" do
    setup do
      dir = Path.join(System.tmp_dir!(), "cm-fingerprint-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([dir, "acme", "html"]))
      # Empty the set on the way out: the scripts are the node's, and a case
      # that leaves an uppercasing script loaded would rewrite another file's
      # export.
      on_exit(fn ->
        Plugins.load("/nonexistent/cm-plugins")
        File.rm_rf!(dir)
      end)

      %{dir: dir}
    end

    defp script!(dir, name, source) do
      path = Path.join([dir, "acme", "html", "#{name}.exs"])
      File.write!(path, source)
      path
    end

    test "is the same for the same scripts, however often they are read", %{dir: dir} do
      script!(dir, "01-keep", ~S|html|)
      Plugins.load(dir)
      first = Plugins.fingerprint()

      Plugins.load(dir)

      assert Plugins.fingerprint() == first
    end

    test "changes when a script changes, which is what makes a cached body stale", %{dir: dir} do
      script!(dir, "01-keep", ~S|html|)
      Plugins.load(dir)
      before = Plugins.fingerprint()

      script!(dir, "01-keep", ~S{html |> String.upcase()})
      Plugins.load(dir)

      refute Plugins.fingerprint() == before
    end

    test "changes when a script is added, and returns when it is removed", %{dir: dir} do
      script!(dir, "01-keep", ~S|html|)
      Plugins.load(dir)
      alone = Plugins.fingerprint()

      script!(dir, "02-extra", ~S|html|)
      Plugins.load(dir)
      refute Plugins.fingerprint() == alone

      File.rm!(Path.join([dir, "acme", "html", "02-extra.exs"]))
      Plugins.load(dir)
      assert Plugins.fingerprint() == alone
    end
  end

  describe "a page exported with a script" do
    setup do
      dir = Path.join(System.tmp_dir!(), "cm-plugins-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([dir, "acme", "html"]))

      File.write!(
        Path.join([dir, "acme", "html", "rewrite.exs"]),
        ~S|String.replace(html, "https://intranet", "https://wiki")|
      )

      TestConfig.put(:plugins_dir, dir)
      Plugins.load()

      # The loaded scripts are the node's; the folder goes back with the test
      # (see `TestConfig`), and this empties the set it left behind.
      on_exit(fn ->
        Plugins.load("/nonexistent/cm-plugins")
        File.rm_rf!(dir)
      end)

      :ok
    end

    # The deployment's rule is the one an export follows: the HTML a script
    # produced is the HTML that becomes Markdown.
    test "is converted from the HTML the script left" do
      assert ConfluencePhxMirror.Export.Markdown.from_html(
               ~s(<p><a href="https://intranet/x">x</a></p>),
               %{}
             ) =~ "[x](https://wiki/x)"
    end
  end

  describe "reading the folder" do
    setup do
      # The loaded scripts are the node's, so a case that loads a folder has to
      # put the folder it found back — otherwise the fixture's scripts answer for
      # every later case in this run.
      on_exit(fn -> Plugins.load("/nonexistent/cm-plugins") end)

      dir = Path.join(System.tmp_dir!(), "cm-plugins-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([dir, "acme", "html"]))
      File.mkdir_p!(Path.join([dir, "acme", "macro"]))

      File.write!(
        Path.join([dir, "acme", "html", "02-second.exs"]),
        ~S|String.replace(html, "b", "c")|
      )

      File.write!(
        Path.join([dir, "acme", "html", "01-first.exs"]),
        ~S|String.replace(html, "a", "b")|
      )

      File.write!(Path.join([dir, "acme", "macro", "drawio.exs"]), ~S|"<p>drawn</p>"|)
      # A name that ends in `.exs` but cannot be read: a folder somebody made by
      # mistake. It is skipped, not a boot failure.
      File.mkdir_p!(Path.join([dir, "acme", "html", "03-unreadable.exs"]))
      # Not a hook: a folder with a name the mirror does not run.
      File.mkdir_p!(Path.join([dir, "acme", "notes"]))

      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "a folder is read by plugin, then by hook, then by file name", %{dir: dir} do
      TestConfig.put(:plugins_dir, dir)

      :ok = Plugins.load()

      assert ["html", "html", "html", "macro"] = Enum.map(Plugins.scripts(), & &1.hook)

      assert ["01-first.exs", "02-second.exs", "03-unreadable.exs"] =
               Plugins.scripts()
               |> Enum.filter(&(&1.hook == "html"))
               |> Enum.map(&Path.basename(&1.path))

      # The unreadable one contributes nothing, and the two that run still run.
      assert Plugins.html("a", nil) == "c"
      assert Plugins.macro("drawio", %{}, nil) == "<p>drawn</p>"
    end

    test "a folder that is not there holds no scripts" do
      TestConfig.put(:plugins_dir, "/nonexistent/cm-plugins")

      :ok = Plugins.load()

      assert Plugins.scripts() == []
    end
  end
end
