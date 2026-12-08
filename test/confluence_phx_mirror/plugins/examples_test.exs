defmodule ConfluencePhxMirror.Plugins.ExamplesTest do
  @moduledoc """
  The examples the documentation quotes, run.

  A snippet in a manual is code that nobody compiles, so it is the first thing to
  rot: the day `Floki` was allowed in the sandbox, the guide's own example
  answered with an undefined function and looked fine. These cases load
  `examples/plugins` through the real loader and run each script on the input its
  hook is given — the same inputs the playground builds — so a broken example
  fails the build instead of the reader.
  """

  # Serial: loading a folder sets the scripts every other test in this node would
  # then run.
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Plugins

  @dir Path.join(File.cwd!(), "examples/plugins")

  setup do
    Plugins.load(@dir)
    on_exit(fn -> Plugins.load("/nonexistent/cm-plugins") end)
    :ok
  end

  test "the folder holds the plugins the guide promises" do
    hooks = Plugins.scripts() |> Enum.map(&{&1.plugin, &1.hook}) |> Enum.uniq()

    assert {"acme", "html"} in hooks
    assert {"acme", "markdown"} in hooks
    assert {"acme", "macro"} in hooks
  end

  test "every script in the folder runs on an input its hook would be given" do
    for script <- Plugins.scripts() do
      assert {:ok, _result} = Plugins.preview(script.hook, input(script.hook), nil, script.source),
             "#{script.path} does not run in the #{script.hook} hook"
    end
  end

  test "the intranet links point at the wiki instead" do
    html = ~s(<p><a href="https://intranet.example.com/wiki/LOAD01">Load</a></p>)

    assert Plugins.html(html, nil) == ~s(<p><a href="/intranet/wiki/LOAD01">Load</a></p>)
  end

  test "an outward link opens in a new tab, an internal one does not" do
    html = ~s(<p><a href="https://example.org/x">out</a><a href="/spaces/DS">in</a></p>)

    assert Plugins.html(html, nil) ==
             ~s(<p><a target="_blank" href="https://example.org/x">out</a><a href="/spaces/DS">in</a></p>)
  end

  test "an em dash becomes two hyphens" do
    assert Plugins.markdown("a — b", nil) == "a -- b"
  end

  test "the macro script draws the two macros it names and declines the rest" do
    assert Plugins.macro("drawio", %{"diagram-name" => "flow"}, nil) ==
             ~s(<figure class="drawio"><img src="/drawio/flow.png"></figure>)

    assert Plugins.macro("toc", %{}, nil) =~ "table of contents"
    assert Plugins.macro("gliffy", %{}, nil) == nil
  end

  # The input each hook is handed in a run: a page's exported HTML, the Markdown
  # it became, a macro's own name and parameters.
  defp input("html"), do: ~s(<p><a href="https://example.org/x">x</a> — done</p>)
  defp input("markdown"), do: "a — b\n"
  defp input("macro"), do: %{"name" => "drawio", "attrs" => %{"diagram-name" => "flow"}}
end
