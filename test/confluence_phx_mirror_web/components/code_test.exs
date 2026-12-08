defmodule ConfluencePhxMirrorWeb.CodeTest do
  @moduledoc """
  Rendering a function's documentation: the Markdown its author wrote, shown as
  something to read rather than as markup for something else to act on.

  The cases use the shapes real documentation has — prose wrapped at eighty
  columns, `## Examples`, a fenced session — because those are what looked wrong
  when the raw text was printed.
  """

  use ExUnit.Case, async: true

  alias ConfluencePhxMirrorWeb.Code

  defp rendered(text), do: text |> Code.documentation() |> Phoenix.HTML.safe_to_string()

  test "prose wrapped over several lines is one paragraph" do
    doc = """
    The first array determines the default value of the result
    and whether or not the array is fixed size.
    """

    assert rendered(doc) ==
             ~s(<p class="mb-2">The first array determines the default value of the result and whether or not the array is fixed size.</p>)
  end

  test "a heading is a heading, not three hashes" do
    assert rendered("## Examples") =~ ~s(<p class="mt-3 font-semibold">Examples</p>)
  end

  test "a fenced session is code, with its lines kept" do
    doc = """
    An example:

    ```erlang
    1> A = array:new().
    ```
    """

    html = rendered(doc)

    assert html =~ "<pre"
    assert html =~ "1&gt; A = array:new()."
    refute html =~ "```"
  end

  test "an Elixir fence is highlighted; a language this build has no lexer for is not" do
    elixir = rendered("```elixir\nhtml |> String.upcase()\n```")
    erlang = rendered("```erlang\n1> ok.\n```")

    assert elixir =~ ~s(code-elixir)
    refute erlang =~ ~s(code-elixir)
  end

  test "backticks name code" do
    assert rendered("See also `concat/2`.") =~
             ~s(<code class="rounded bg-base-200/60 px-1 font-mono">concat/2</code>)
  end

  test "markup inside documentation is shown, never rendered" do
    html = rendered("Pass `<script>alert(1)</script>` to it.")

    refute html =~ "<script"
    assert html =~ "&lt;script&gt;"
  end
end
