defmodule ConfluencePhxMirror.Plugins.Playground do
  @moduledoc """
  Trying a script on one real page, without saving it into the folder.

  A plugin is a decision about what every page becomes, and the folder is the
  wrong place to find out whether a script does what it says: drop it in, run a
  sync, read the export, notice that `Floki.find/2` answered `[]` because the
  page has no such table anyway. The playground asks the same question of one
  page and prints the answer.

  **The inputs are the run's own.** A draft is given the text the next script in
  its hook would receive — a page's `export_view` body after the folder's `html`
  scripts, or the Markdown that came out of the conversion for `markdown` — built
  by the same code the run uses. A draft is therefore *last in its hook's chain*:
  it sees what a script appended to the folder would see, not what the first one
  would. The screen says so, and shows the input text it used.

  `run/4` never swallows anything: the value, what the script printed, how long
  it took and — unlike a real run, where a broken script costs one rewriting —
  the error that stopped it.
  """

  alias ConfluencePhxMirror.Export.Markdown
  alias ConfluencePhxMirror.Plugins

  @hooks ~w(html markdown macro)

  @typedoc "A draft's outcome, with the input it was given."
  @type outcome :: %{
          hook: String.t(),
          input: term(),
          facts: map(),
          result: {:ok, map()} | {:error, map()}
        }

  @doc "The hooks the playground can try a script in."
  @spec hooks() :: [String.t()]
  def hooks, do: @hooks

  @doc """
  Runs `source` on the input a script in `hook` would get for `page`.

  `macro` is `%{"name" => …, "attrs" => …}` for the macro hook, and ignored by
  the other two.
  """
  @spec run(String.t(), map(), map() | nil, String.t()) :: outcome()
  def run(hook, page, macro, source) do
    facts = Plugins.page_facts(page)
    input = input(hook, page, macro)

    %{hook: hook, input: input, facts: facts, result: Plugins.preview(hook, input, facts, source)}
  end

  @doc """
  The text (or macro map) a script in `hook` receives for this page.

  `html` scripts see the page's body as the site exported it, after the folder's
  own `html` scripts; `markdown` scripts see the converted Markdown, after the
  folder's `markdown` scripts.
  """
  @spec input(String.t(), map(), map() | nil) :: term()
  def input("html", page, _macro),
    do: Plugins.html(page.body_export || "", Plugins.page_facts(page))

  def input("markdown", page, _macro), do: Markdown.from_html(page.body_export, %{page: page})
  def input("macro", _page, %{"name" => _, "attrs" => _} = macro), do: macro
  def input("macro", _page, _no_macro), do: %{"name" => "", "attrs" => %{}}

  @doc """
  What the answer box shows: a script's text as itself, anything else as the
  terms it answered with.
  """
  @spec shown(outcome()) :: String.t()
  def shown(%{result: {:ok, %{value: value}}}) when is_binary(value), do: value

  def shown(%{result: {:ok, %{value: nil}}}),
    do: "nil — the script declined, and the mirror keeps its own drawing"

  def shown(%{result: {:ok, %{inspected: inspected}}}), do: inspected
  def shown(%{result: {:error, %{message: message}}}), do: message
end
