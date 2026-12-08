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
  A function's documentation, written in Markdown by the library's author.

  Rendered here rather than shown raw, because raw text is what a reader sees
  when nobody rendered it: `## Examples`, three backticks and a fence language
  are markup for something else to act on. The subset is the subset
  documentation uses — headings, fenced code, inline code, paragraphs — and every
  piece is escaped by this module, so a doc that talks about `<script>` shows
  `<script>`.

  A fence that names Elixir is highlighted as Elixir; anything else (Erlang, a
  console session, an unknown language) is shown as code without colour, because
  a lexer this build does not carry is not a reason to guess.
  """
  # The answer is `escape/1`'s output and `highlight/2`'s markup, nothing else.
  # sobelow_skip ["XSS.Raw"]
  @spec documentation(String.t()) :: Phoenix.HTML.safe()
  def documentation(text) when is_binary(text) do
    text
    |> parts()
    |> Enum.map_join(&note/1)
    |> raw()
  end

  # Text, then a fence, then text again: a small state machine over lines, which
  # is what Markdown is. Consecutive lines are one paragraph — documentation is
  # written wrapped at eighty columns, and a paragraph is not one sentence per
  # line.
  @nothing %{blocks: [], mode: :text, buffer: [], lang: ""}

  defp parts(text) do
    text
    |> String.split("\n")
    |> Enum.reduce(@nothing, &line/2)
    |> flush()
    |> Map.fetch!(:blocks)
    |> Enum.reverse()
  end

  defp line(line, %{mode: :code} = state) do
    if fence?(line) do
      %{state | mode: :text, lang: "", buffer: []} |> close_code(state)
    else
      %{state | buffer: [line | state.buffer]}
    end
  end

  defp line(line, %{mode: :text} = state) do
    case Regex.run(~r/^```(\w*)\s*$/, line) do
      [_, lang] ->
        %{flush(state) | mode: :code, lang: lang}

      nil ->
        text_line(line, state)
    end
  end

  defp text_line(line, state) do
    case Regex.run(~r/^#+\s+(.*)$/, line) do
      [_, heading] ->
        %{flush(state) | blocks: [{:heading, String.trim(heading)} | state.blocks]}

      nil ->
        if String.trim(line) == "",
          do: flush(state),
          else: %{state | buffer: [line | state.buffer]}
    end
  end

  defp close_code(state, %{mode: :code, lang: lang, buffer: code}) do
    block = {:code, lang, code |> Enum.reverse() |> Enum.join("\n") |> String.trim("\n")}
    %{state | blocks: [block | state.blocks]}
  end

  defp flush(%{buffer: []} = state), do: state

  defp flush(%{mode: :code} = state), do: state

  defp flush(state) do
    paragraph = state.buffer |> Enum.reverse() |> Enum.join(" ")
    %{state | buffer: [], blocks: [{:text, paragraph} | state.blocks]}
  end

  defp fence?(line), do: Regex.match?(~r/^```\w*\s*$/, line)

  defp note({:code, lang, code}), do: code_note(lang, code)
  defp note({:heading, text}), do: ~s(<p class="mt-3 font-semibold">#{inline(text)}</p>)
  defp note({:text, text}), do: ~s(<p class="mb-2">#{inline(text)}</p>)

  defp code_note(lang, code) do
    kind = if lang in ["elixir", "ex", "iex"], do: :elixir, else: :text
    code |> highlight(kind) |> safe_to_string()
  end

  # `text` between backticks names something a reader is meant to recognise. The
  # text is escaped first, so what lands between the tags is already inert.
  defp inline(text) do
    Regex.replace(~r/`([^`]+)`/, escape(text), fn _, name ->
      ~s(<code class="rounded bg-base-200/60 px-1 font-mono">#{name}</code>)
    end)
  end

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
