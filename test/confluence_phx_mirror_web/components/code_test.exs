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

  # The code is a tree of coloured spans, so "what it says" is its text.
  defp shown(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text()

  test "prose wrapped over several lines is one paragraph" do
    doc = """
    The first array determines the default value of the result
    and whether or not the array is fixed size.
    """

    html = rendered(doc)

    assert html =~ "<p"
    assert html =~ "The first array determines the default value of the result"
    assert html =~ "and whether or not the array is fixed size."
    assert length(String.split(html, "<p")) == 2
  end

  test "a heading is a heading, not three hashes" do
    assert rendered("## Examples") =~ ~s(<p class="mt-3 mb-1 font-semibold">Examples</p>)
    refute rendered("## Examples") =~ "## "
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
    assert shown(html) =~ "1> A = array:new()."
    # A code block is monospace and set apart, not a paragraph that happens to be
    # indented.
    assert html =~ "font-mono"
    refute html =~ "```"
  end

  test "an Elixir fence is highlighted; a language this build has no lexer for is not" do
    elixir = rendered("```elixir\nhtml |> String.upcase()\n```")
    erlang = rendered("```erlang\n1> ok.\n```")

    assert elixir =~ ~s(code-elixir)
    assert erlang =~ ~s(code-erlang)
    refute erlang =~ ~s(code-elixir)
  end

  test "backticks name code" do
    assert rendered("See also `concat/2`.") =~
             ~s(<code class="rounded bg-base-200/60 px-1 font-mono">concat/2</code>)
  end

  test "the rest of Markdown's shapes survive as their own shape" do
    doc = """
    - one
    - **two**

    1. first
    2. second

    > quoted

    ---

    An *emphasis* and a [link](https://example.org), and `x` inline.
    """

    html = rendered(doc)

    assert html =~ "<ul"
    assert html =~ "<li>one</li>"
    assert html =~ "<strong>two</strong>"
    assert html =~ "<ol"
    assert html =~ "<blockquote"
    assert html =~ "<hr"
    assert html =~ "<em>emphasis</em>"
    assert shown(html) =~ "link"
    assert html =~ "font-mono"
  end

  test "markup inside documentation is shown, never rendered" do
    html = rendered("Pass `<script>alert(1)</script>` to it.")

    refute html =~ "<script"
    assert html =~ "&lt;script&gt;"
  end
end
