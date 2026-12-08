defmodule ConfluencePhxMirrorWeb.Code do
  @moduledoc """
  Colour for what the admin playground shows: a page's HTML, the Markdown it
  became, a script, a failure.

  Lexing happens on the server (`Makeup`), so the playground stays one page of
  HTML with no JavaScript editor to load, and the text a person is looking at is
  the text the sandbox was given — escaped and wrapped in spans, never
  reformatted. That last point matters: an HTML block that was pretty-printed
  here would no longer be the string a script sees, and the playground's whole
  claim is that it is.

  Markdown has no lexer here and reads as itself; it is escaped and shown plain.
  """

  use Phoenix.Component

  import Phoenix.HTML, only: [raw: 1, safe_to_string: 1]

  @typedoc "Which colouring the text wants."
  @type kind :: :html | :elixir | :text

  @doc """
  The text as spans: HTML by its tags and attribute values, Elixir by its terms,
  everything else escaped and plain.
  """
  @spec highlight(String.t(), kind()) :: Phoenix.HTML.safe()
  def highlight(text, :html) when is_binary(text),
    do: lex(text, Makeup.Lexers.HTMLLexer, "html")

  def highlight(text, :elixir) when is_binary(text),
    do: lex(text, Makeup.Lexers.ElixirLexer, "elixir")

  def highlight(text, _plain) when is_binary(text), do: plain(text)

  @doc """
  A scrollable box of coloured text.

  The wrapper carries the caller's classes so a box can be told apart — the
  playground marks a failure with an edge, not with a tint.
  """
  attr :id, :string, required: true
  attr :text, :string, required: true
  attr :kind, :atom, default: :text
  attr :class, :any, default: nil

  def code_block(assigns) do
    assigns = assign(assigns, :body, highlight(assigns.text, assigns.kind))

    ~H"""
    <div id={@id} class={["overflow-auto rounded-lg bg-base-200/60 p-3 text-[11px]", @class]}>
      {@body}
    </div>
    """
  end

  # Makeup escapes the text it is given and emits only its own spans, so the `raw`
  # here is the lexer's output and nothing else. Sobelow cannot see through that.
  # sobelow_skip ["XSS.Raw"]
  defp lex(text, lexer, language) do
    Makeup.highlight(text, lexer: lexer) |> named(language) |> raw()
  end

  # Makeup names its wrapper `highlight`; the language goes beside it so the
  # stylesheet can say that, in HTML, a *string* is an attribute value — the text
  # between tags is a string token there as well, and colouring a page's words is
  # not highlighting.
  defp named(markup, language) do
    String.replace_prefix(
      markup,
      ~s(<pre class="highlight">),
      ~s(<pre class="highlight code-#{language}">)
    )
  end

  # `escape/1` is `Phoenix.HTML.html_escape/1`, so every character of the text is
  # escaped before it reaches the tuple.
  # sobelow_skip ["XSS.Raw"]
  defp plain(text) do
    ~s(<pre class="highlight"><code>#{escape(text)}</code></pre>) |> raw()
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> safe_to_string()
end
