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
  # Enough to see the shape of a module's API without a wall of text.
  @function_limit 200

  @builtin %{
    "html" =>
      "# The page's HTML, before it becomes Markdown.\nString.replace(html, \"—\", \"--\")\n",
    "markdown" => "# The converted Markdown.\nString.replace(markdown, \"—\", \"--\")\n",
    "macro" =>
      "# Draw one macro; nil declines and the mirror keeps its own drawing.\nif macro[\"name\"] == \"drawio\", do: \"<p>a diagram</p>\"\n"
  }

  @doc """
  A script to start from — the draft box is never empty.

  The first example in `examples/plugins` for the hook, when the checkout has the
  folder, so the starting point is code the suite runs; otherwise a small script
  that does something visible and harmless. Either way the screen names where it
  came from, and typing replaces it.
  """
  @spec starter(String.t()) :: %{source: String.t(), path: String.t() | nil}
  def starter(hook) do
    example(hook) || %{source: Map.fetch!(@builtin, hook), path: nil}
  end

  # Examples are part of the repository, not of a release, so a deployment
  # without them falls back rather than showing an empty box. The paths come from
  # `Path.wildcard/1` under a folder this module builds, never from a caller.
  # sobelow_skip ["Traversal.FileModule"]
  defp example(hook) do
    folder = Path.join([File.cwd!(), "examples", "plugins"])

    folder
    |> Path.join(["*", hook, "*.exs"])
    |> Path.wildcard()
    |> Enum.sort()
    |> List.first()
    |> case do
      nil -> nil
      path -> %{source: File.read!(path), path: Path.relative_to(path, File.cwd!())}
    end
  end

  # A deployment without the examples folder still gets a draft box with
  # something in it: each of these runs and does something visible.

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

  # Modules a person reaches for first when a script needs the outside world.
  @asked_about [File, System, Process, Node, Port, :os, :httpc, :ets, :rpc, Code, :timer]

  @doc """
  What the screen has to say before a person can write a script in it: which
  hook is asked what, what a script may call, and how long it may run.

  The allowed and refused modules are read from the allowlist the sandbox
  actually enforces (`ConfluencePhxMirror.Plugins.Allowlist`), not from a list
  kept beside it — a help page that disagrees with the sandbox is worse than no
  help page, because it is believed.
  """
  @spec help() :: map()
  def help do
    allowed = allowed_modules()

    %{
      hooks: Enum.map(@hooks, &%{name: &1, in_scope: in_scope(&1), answer: answer(&1)}),
      allowed: names(allowed),
      refused: @asked_about |> Enum.reject(&(&1 in allowed)) |> names(),
      budgets: Plugins.limits(),
      fingerprint: Plugins.fingerprint(),
      scripts: length(Plugins.scripts()),
      facts: ~w(space_key confluence_id title source_url)
    }
  end

  defp in_scope("html"), do: ~w(html page)
  defp in_scope("markdown"), do: ~w(markdown page)
  defp in_scope("macro"), do: ~w(macro page)

  defp answer("html"), do: "the HTML that becomes Markdown"
  defp answer("markdown"), do: "the Markdown a reader downloads"
  defp answer("macro"), do: "HTML for that macro, or nil to decline"

  defp names(modules), do: modules |> Enum.map(&inspect/1) |> Enum.sort()

  # `allowed` and Dune's shims (a call that is allowed with a substitution) are
  # both calls a script can make.
  defp allowed_functions do
    ConfluencePhxMirror.Plugins.Allowlist.spec().modules
    |> Enum.flat_map(fn {module, funs} ->
      for {fun, arity, status} <- funs, callable?(status), do: {module, fun, arity}
    end)
    |> Enum.uniq()
  end

  defp callable?(:allowed), do: true
  defp callable?({:shimmed, _module, _fun}), do: true
  defp callable?(_restricted), do: false

  # A module is "allowed" when at least one of its functions is: that is what a
  # script can actually call.
  defp allowed_modules do
    ConfluencePhxMirror.Plugins.Allowlist.spec().modules
    |> Enum.flat_map(fn {module, funs} ->
      if Enum.any?(funs, fn {_fun, _arity, status} -> status == :allowed end),
        do: [module],
        else: []
    end)
    |> Enum.reject(&(&1 == Kernel.SpecialForms))
  end

  # Three scripts that log what they are handed and answer it unchanged: a
  # starting point an operator can watch work before writing a rule that changes
  # anything.
  @stubs %{
    "html" => """
    # Logs what the html hook receives and passes it on unchanged.
    IO.puts("html for " <> (page["title"] || "a page") <> ", " <> Integer.to_string(String.length(html)) <> " characters")
    html
    """,
    "markdown" => """
    # Logs the converted Markdown and passes it on unchanged.
    IO.puts("markdown for " <> (page["title"] || "a page") <> ", " <> Integer.to_string(String.length(markdown)) <> " characters")
    markdown
    """,
    "macro" => """
    # Logs every macro it is asked about and declines, so the mirror draws it.
    IO.puts("macro: " <> macro["name"])
    nil
    """
  }

  @doc """
  Writes a log-and-pass-through script for each hook into `folder`.

  `folder` is a plugin directory (`ConfluencePhxMirror.Plugins.dir/0` by
  default); the scripts land in `example/<hook>/01-log-and-pass.exs`. A file that
  is already there is **not** overwritten — an operator's edit is theirs, and a
  button called "generate" is not a button called "reset" — so the answer says
  what was written and what was left alone.
  """
  @spec stubs(Path.t() | nil) ::
          {:ok, %{written: [String.t()], kept: [String.t()]}} | {:error, term()}
  def stubs(folder \\ nil) do
    folder = folder || Plugins.dir()

    Enum.reduce_while(@stubs, {:ok, %{written: [], kept: []}}, fn {hook, source}, {:ok, acc} ->
      path = Path.join([folder, "example", hook, "01-log-and-pass.exs"])

      with :ok <- File.mkdir_p(Path.dirname(path)),
           {:ok, result} <- write_once(path, source) do
        {:cont, {:ok, Map.update!(acc, result, &[Path.relative_to(path, folder) | &1])}}
      else
        {:error, reason} -> {:halt, {:error, {path, reason}}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, %{written: Enum.reverse(acc.written), kept: Enum.reverse(acc.kept)}}
      error -> error
    end)
  end

  defp write_once(path, source) do
    if File.exists?(path) do
      {:ok, :kept}
    else
      case File.write(path, source) do
        :ok -> {:ok, :written}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  The functions a script may call whose name contains `query` — the help panel's
  live search.

  A module and a function name both match, and the answer is written the way a
  script calls it (`"Enum.map/2"`). Empty for an empty query: a list of every
  function in the allowlist is a wall, not help.
  """
  @spec functions(String.t()) :: [String.t()]
  def functions(query) do
    query = query |> to_string() |> String.trim()

    if query == "" do
      []
    else
      allowed_functions()
      |> Enum.filter(&String.contains?(String.downcase(label(&1)), String.downcase(query)))
      |> Enum.sort_by(&label/1)
      |> Enum.take(@function_limit)
      |> Enum.map(&label/1)
    end
  end

  @doc """
  What one function does: its signature, its types and the documentation its
  author wrote — `Floki.attr/4` rather than the bare words `Floki.attr/4`.

  Read from the loaded module's own docs and specs (`Code.fetch_docs/1`,
  `Code.Typespec.fetch_specs/1`), so it is the version the sandbox is running,
  not a copy of the manual. A dependency shipped without docs answers
  `{:error, :no_docs}` and the screen says so instead of showing nothing.
  """
  @spec docs(String.t()) :: {:ok, map()} | {:error, :unknown_function | :no_docs}
  def docs(subject) do
    case Enum.find(allowed_functions(), &(label(&1) == subject)) do
      nil -> {:error, :unknown_function}
      {module, fun, arity} -> documented(module, fun, arity)
    end
  end

  defp label({module, fun, arity}), do: "#{inspect(module)}.#{fun}/#{arity}"

  defp documented(module, fun, arity) do
    case Code.fetch_docs(module) do
      {:docs_v1, _anno, _language, _format, _module_doc, _meta, entries} ->
        entry = Enum.find(entries, &match?({{:function, ^fun, ^arity}, _, _, _, _}, &1))

        case entry do
          nil ->
            {:error, :no_docs}

          {{:function, _fun, _arity}, _anno, signature, doc, _meta} ->
            {:ok,
             %{
               subject: label({module, fun, arity}),
               signature: signature(signature, fun, arity),
               spec: spec(module, fun, arity),
               doc: doc_text(doc)
             }}
        end

      _no_docs_chunk ->
        {:error, :no_docs}
    end
  end

  defp signature([signature | _rest], _fun, _arity) when is_binary(signature), do: signature
  defp signature(_none, fun, arity), do: "#{fun}/#{arity}"

  # Only the specs of this function, printed as a script would have to write
  # them; a dependency without specs answers nil rather than an empty list.
  defp spec(module, fun, arity) do
    case Code.Typespec.fetch_specs(module) do
      {:ok, specs} ->
        case List.keyfind(specs, {fun, arity}, 0) do
          nil ->
            nil

          {_fun_arity, type_specs} ->
            type_specs
            |> Enum.map(&Code.Typespec.spec_to_quoted(fun, &1))
            |> Enum.map_join("\n", &Macro.to_string/1)
        end

      :error ->
        nil
    end
  end

  defp doc_text(%{"en" => text}) when is_binary(text), do: String.trim_trailing(text)
  defp doc_text(_none), do: nil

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
  terms it answered with — and, on a failure, the compiler's own explanation
  under the headline it gives, because "errors have been logged" is not one.
  """
  @spec shown(outcome()) :: String.t()
  def shown(%{result: {:ok, %{value: value}}}) when is_binary(value), do: value

  def shown(%{result: {:ok, %{value: nil}}}),
    do: "nil — the script declined, and the mirror keeps its own drawing"

  def shown(%{result: {:ok, %{inspected: inspected}}}), do: inspected
  def shown(%{result: {:error, failure}}), do: failure |> explained() |> String.trim()

  # "errors have been logged" beside the log nobody here can see is a sentence
  # that costs the reader a minute and tells them nothing; when Dune kept the
  # compiler's own words, those are the answer.
  defp explained(%{message: _headline, stdio: stdio}) when is_binary(stdio) and stdio != "",
    do: stdio

  defp explained(%{message: message}), do: message
end
