defmodule ConfluencePhxMirror.Plugins.PlaygroundTest do
  @moduledoc """
  What a draft is tried on.

  The promise the playground makes is that a draft receives *the run's own*
  inputs, so the cases here are about where that text comes from: the page's
  exported body for `html`, the converted Markdown for `markdown`, the macro's
  name and parameters for `macro`. A page is built as a struct rather than
  inserted: what the box shows depends on the page's fields, not on a database.
  """

  # Serial on purpose: the folder a deployment has loaded is the node's, and one
  # case here loads a folder so the input is built after a script has run.
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Mirror.Page
  alias ConfluencePhxMirror.Plugins
  alias ConfluencePhxMirror.Plugins.Playground
  alias ConfluencePhxMirror.TestConfig

  defp page(attrs \\ %{}) do
    struct(
      %Page{},
      Map.merge(
        %{
          confluence_id: 131_089,
          title: "Lay out your page",
          body_export: "<h2>Layout</h2><p>one</p>",
          external_url: "http://localhost:8090/pages/131089"
        },
        attrs
      )
    )
  end

  # Scripts loaded once, empty afterwards: a case that left its folder in place
  # would be the next case's input.
  defp load(folder) do
    TestConfig.put(:plugins_dir, folder)
    Plugins.load()

    # `TestConfig` puts the folder back by itself; what needs undoing is the
    # scripts it was loaded with.
    on_exit(fn -> Plugins.load("/nonexistent/cm-plugins") end)
  end

  describe "the input a draft receives" do
    test "the html hook gets the page's exported body, after the folder's own scripts" do
      folder = Path.join(System.tmp_dir!(), "cm-play-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([folder, "acme", "html"]))

      File.write!(
        Path.join([folder, "acme", "html", "01-mark.exs"]),
        ~S|String.replace(html, "one", "one, rewritten")|
      )

      load(folder)

      assert Playground.input("html", page(), nil) ==
               "<h2>Layout</h2><p>one, rewritten</p>"
    end

    test "the markdown hook gets the Markdown the conversion produced" do
      load("/nonexistent/cm-plugins")

      converted = Playground.input("markdown", page(), nil)

      assert converted =~ "## Layout"
      assert converted =~ "one"
      refute converted =~ "<h2>"
    end

    test "the macro hook gets the macro's own name and parameters" do
      macro = %{"name" => "drawio", "attrs" => %{"diagram" => "flow"}}

      assert Playground.input("macro", page(), macro) == macro
    end

    test "the macro hook without a macro answers empty inputs rather than crashing" do
      assert Playground.input("macro", page(), nil) == %{"name" => "", "attrs" => %{}}
    end
  end

  describe "example stubs" do
    setup do
      dir = Path.join(System.tmp_dir!(), "cm-stubs-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "one log-and-pass script per hook, and each of them runs", %{dir: dir} do
      assert {:ok, %{written: written, kept: []}} = Playground.stubs(dir)
      assert length(written) == 3

      for hook <- Playground.hooks() do
        source = File.read!(Path.join([dir, "example", hook, "01-log-and-pass.exs"]))
        assert {:ok, %{stdio: stdio}} = Plugins.preview(hook, input(hook), %{}, source)
        assert stdio != ""
      end
    end

    test "the draft box starts with exactly the script the button writes", %{dir: dir} do
      {:ok, %{kept: []}} = Playground.stubs(dir)

      for hook <- Playground.hooks() do
        written_source = File.read!(Path.join([dir, "example", hook, "01-log-and-pass.exs"]))

        assert Playground.starter(hook) == written_source
      end
    end

    test "a second press keeps what is there instead of overwriting it", %{dir: dir} do
      {:ok, _} = Playground.stubs(dir)
      path = Path.join([dir, "example", "html", "01-log-and-pass.exs"])
      File.write!(path, "# edited by hand\nhtml\n")

      assert {:ok, %{written: [], kept: kept}} = Playground.stubs(dir)
      assert length(kept) == 3
      assert File.read!(path) == "# edited by hand\nhtml\n"
    end

    defp input("html"), do: "<p>x</p>"
    defp input("markdown"), do: "x\n"
    defp input("macro"), do: %{"name" => "drawio", "attrs" => %{}}
  end

  describe "the help the screen shows" do
    test "names the hooks, what they are given and what they must answer" do
      help = Playground.help()

      assert Enum.map(help.hooks, & &1.name) == Playground.hooks()
      html = Enum.find(help.hooks, &(&1.name == "html"))

      assert html.in_scope == ~w(html page)
      assert html.answer =~ "HTML"
    end

    test "reads what is allowed and refused from the allowlist the sandbox enforces" do
      help = Playground.help()

      assert "Floki" in help.allowed
      assert "Enum" in help.allowed
      assert "File" in help.refused
      assert "System" in help.refused
    end

    test "names the version of the script set, so a stale conversion can be seen" do
      help = Playground.help()

      assert help.fingerprint =~ ~r/^[0-9a-f]{16}$/
      assert help.scripts == 0
    end

    test "reports the budgets the deployment configured, not a copy of the defaults" do
      TestConfig.put(:plugin_limits, timeout_ms: 5_000)

      assert %{timeout_ms: 5_000, max_length: 60_000} = Playground.help().budgets
      assert Plugins.limits().timeout_ms == 5_000
    end

    test "states the budgets the run applies" do
      assert %{timeout_ms: 2_000, max_length: 60_000} = Playground.help().budgets
    end
  end

  describe "a draft's outcome" do
    setup do
      load("/nonexistent/cm-plugins")
      :ok
    end

    test "carries the input, the page's facts and the answer" do
      outcome =
        Playground.run("html", page(%{space: %{key: "DS"}}), nil, ~S|String.upcase(html)|)

      assert outcome.facts["space_key"] == "DS"
      assert outcome.facts["title"] == "Lay out your page"
      assert outcome.input == "<h2>Layout</h2><p>one</p>"
      assert {:ok, %{value: "<H2>LAYOUT</H2><P>ONE</P>"}} = outcome.result
    end

    test "reads as the answer itself when the answer is text" do
      outcome = Playground.run("markdown", page(), nil, ~S|markdown <> "\nextra"|)

      assert Playground.shown(outcome) =~ "extra"
    end

    test "reads as a declined drawing when a macro script has no opinion" do
      outcome = Playground.run("macro", page(), %{"name" => "gliffy", "attrs" => %{}}, ~S|nil|)

      assert Playground.shown(outcome) =~ "declined"
    end

    test "reads as the failure when the script broke" do
      outcome = Playground.run("html", page(), nil, ~S|File.cwd!()|)

      assert Playground.shown(outcome) =~ "restricted"
    end

    test "reads as what the compiler said, not as a pointer to a log" do
      outcome = Playground.run("html", page(), nil, ~S|map[1]|)

      assert Playground.shown(outcome) =~ ~s(undefined variable "map")
      refute Playground.shown(outcome) =~ "errors have been logged"
    end
  end
end
