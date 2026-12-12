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
  @type kind :: :html | :elixir | :erlang | :text

  @doc """
  The text as spans: HTML by its tags and attribute values, Elixir by its terms,
  everything else escaped and plain.
  """
  @spec highlight(String.t(), kind()) :: Phoenix.HTML.safe()
  def highlight(text, :html) when is_binary(text),
    do: lex(text, Makeup.Lexers.HTMLLexer, "html")

  def highlight(text, :elixir) when is_binary(text),
    do: lex(text, Makeup.Lexers.ElixirLexer, "elixir")

  def highlight(text, :erlang) when is_binary(text),
    do: lex(text, Makeup.Lexers.ErlangLexer, "erlang")

  def highlight(text, _plain) when is_binary(text), do: plain(text)

  @doc """
  A function's documentation, which its author wrote in Markdown.

  Rendered as Markdown rather than shown as text: `## Examples`, a fence and a
  backtick are instructions to something that renders, and a reader looking at
  the instructions is looking at the wrong thing.

  `EarmarkParser` turns the text into an AST and this module prints a whitelist of
  it — headings, paragraphs, lists, quotes, code — so the shape is Markdown's and
  what reaches the page is ours: every attribute is dropped, every string is
  escaped, and a fence is handed to the lexer for its language (Elixir, Erlang, or
  uncoloured code for anything this build has no lexer for).
  """
  # The answer is built by `emit/1` from `escape/1` and `highlight/2` only.
  # sobelow_skip ["XSS.Raw"]
  @spec documentation(String.t()) :: Phoenix.HTML.safe()
  def documentation(text) when is_binary(text) do
    text
    |> EarmarkParser.as_ast()
    |> ast()
    |> Enum.map_join(&emit/1)
    |> raw()
  end

  defp ast({_status, nodes, _messages}), do: nodes

  defp emit({"h" <> level, _attrs, children, _meta}) when level in ~w(1 2 3 4 5 6),
    do: ~s(<p class="mt-3 mb-1 font-semibold">#{children(children)}</p>)

  # What each tag is drawn as: a `{tag, class}` wrapper around its children, a
  # void tag printed whole, or `:words` for a tag whose markup a reader does not
  # need (a link's target, a table's cells, anything else).
  @shapes %{
    "p" => {"p", "mb-2"},
    "pre" => {"div", "my-2 overflow-auto rounded-lg bg-base-200/60 p-3 font-mono text-[11px]"},
    "ul" => {"ul", "my-2 list-disc pl-5"},
    "ol" => {"ol", "my-2 list-decimal pl-5"},
    "li" => {"li", nil},
    "blockquote" => {"blockquote", "my-2 border-l-2 border-base-300 pl-3 text-base-content/70"},
    "strong" => {"strong", nil},
    "em" => {"em", nil},
    "hr" => {:void, ~s(<hr class="my-3 border-base-300"/>)},
    "br" => {:void, "<br/>"},
    "a" => :words
  }

  defp emit({"pre", _attrs, children, _meta}), do: shape(Map.fetch!(@shapes, "pre"), children)

  defp emit({"code", attrs, children, _meta}) do
    text = children |> Enum.map_join("", fn child -> if is_binary(child), do: child, else: "" end)

    if language(attrs) == "inline" do
      ~s(<code class="rounded bg-base-200/60 px-1 font-mono">#{escape(text)}</code>)
    else
      kind = kind(language(attrs))
      text |> highlight(kind) |> safe_to_string()
    end
  end

  defp emit(text) when is_binary(text), do: escape(text)

  defp emit({tag, _attrs, children, _meta}), do: shape(Map.get(@shapes, tag, :words), children)

  defp shape({:void, html}, _children), do: html
  defp shape({tag, nil}, children), do: "<#{tag}>#{children(children)}</#{tag}>"

  defp shape({tag, class}, children),
    do: ~s(<#{tag} class="#{class}">#{children(children)}</#{tag}>)

  defp shape(:words, children), do: children(children)

  defp children(children), do: Enum.map_join(children, "", &emit/1)

  defp language(attrs) do
    attrs
    |> List.keyfind("class", 0)
    |> case do
      {_key, class} -> class
      nil -> ""
    end
  end

  defp kind(language) when language in ["elixir", "ex", "iex"], do: :elixir
  defp kind(language) when language in ["erlang", "erl"], do: :erlang
  defp kind(_other), do: :text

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
  # escaped before it reaches the tuple. `documentation/1` builds its answer from
  # those escapes and from `highlight/2`, which is Makeup's own markup.
  # sobelow_skip ["XSS.Raw"]
  defp plain(text) do
    ~s(<pre class="highlight"><code>#{escape(text)}</code></pre>) |> raw()
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> safe_to_string()
end
