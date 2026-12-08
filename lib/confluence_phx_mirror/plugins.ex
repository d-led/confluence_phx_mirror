defmodule ConfluencePhxMirror.Plugins do
  @moduledoc """
  Scripts a deployment adds, in a folder, to say what a page becomes.

  The mirror draws a page the way the site's own storage describes it, and no
  rule fits every deployment: a company rewrites links to its own intranet, a
  team has a macro nobody else runs, an export wants tables tightened before
  Markdown. Those are the deployment's decisions, and they belong in the
  deployment's folder rather than in this source tree.

  ## The folder

      plugins/
        acme/                    <- one plugin, named after whoever wrote it
          html/link-rewrites.exs
          markdown/tighten-tables.exs
          macro/drawio.exs

  The folder is named after the hook it fills — `html`, `markdown`, `macro` — so
  nothing here maps a folder to a name, and a folder called anything else is not
  run. `html` scripts run on a page's HTML before it becomes Markdown, `markdown`
  scripts run on the Markdown that came out, and `macro` scripts draw a macro —
  the site's own key, so a deployment can draw one the mirror does not know, or
  draw one the mirror does know its own way. Scripts run in plugin order and
  then by file name, so `01-…` and `02-…` name their own order.

  `ConfluencePhxMirror.Plugins.dir/0` is where to look: `CM_PLUGINS_DIR`, or
  `plugins` beside the application. A folder that is not there is not a fault —
  most deployments have none.

  ## A script

  An Elixir expression whose last value is the new text. The inputs are in
  scope, so the script never parses its own arguments:

      # plugins/acme/html/link-rewrites.exs
      Regex.replace(~r{href="https://intranet\.example\.com/([^"]+)"}, html, fn _, path ->
        ~s(href="/intranet/\#{path}")
      end)

      # plugins/acme/macros/drawio.exs — html, or nil to decline
      if macro["name"] == "drawio" do
        ~s(<figure class="drawio"><img src="\#{macro["attrs"]["diagram-name"]}.png"></figure>)
      end

  | hook | in scope | answer |
  | --- | --- | --- |
  | `html` | `html`, `page` | the HTML that becomes Markdown |
  | `markdown` | `markdown`, `page` | the Markdown the reader downloads |
  | `macro` | `macro` (`name`, `attrs`), `page` | HTML for that macro, or `nil` to leave it |

  ## What a script can do, and what a broken one costs

  Scripts run in `Dune`: no file system, no environment, no network, no process
  table, plus a timeout, a reduction budget and a heap limit. What they *may*
  call is Dune's default allowlist of pure functions (`String`, `Regex`, `URI`,
  `Enum`, …) extended by `ConfluencePhxMirror.Plugins.Allowlist` with the tools
  for markup: `Floki` (parse, find, walk, print) and `Phoenix.HTML`/`Safe` for
  escaping. A plugin can therefore rewrite a page — with a regular expression or
  with a tree walk — and cannot reach anything else.

  A deployment that is unsure what a script will do should try it against a real
  page first: `/admin/plugins` runs a draft on one page's own input and shows
  what it answered, what it printed, and why it failed, if it did.

  ## The contract of a hook

  A hook either answers or it does not, and the mirror is built so that *not*
  answering is safe:

    * the text the failing script was given goes on to the next script
      **unchanged** — nothing it was half way through is kept;
    * a `macro` script that fails **declines**, so the mirror draws the macro the
      way it would have drawn it without the script;
    * the failure is logged once, and a page is never lost to it.

  So a hook's processing is not guaranteed, and what it returned is not
  guaranteed to be its own: a later script may legitimately change it again. A
  mirror that stopped mirroring because a regular expression was wrong would be
  worse than one that drew the page as the site described it.
  """

  require Logger

  @hooks ~w(html markdown macro)

  # The loaded scripts, as read at boot. `:persistent_term` because it is read
  # once per page and written once per boot.
  @key {__MODULE__, :scripts}

  @default_timeout 2_000
  # `Dune`'s own default is 5 000 characters, which a real script passes.
  @max_length 60_000
  @max_reductions 5_000_000
  # How long past its own budget an evaluation may still answer before this module
  # stops waiting for the sandbox and reports a timeout itself.
  @grace 1_000

  @typedoc "One script, as read from the folder."
  @type script :: %{plugin: String.t(), hook: String.t(), path: String.t(), source: String.t()}

  @doc """
  The folder scripts are read from.

  `CM_PLUGINS_DIR` says otherwise; without it the folder is
  `<user data>/confluence_phx_mirror/plugins` — the operator's own data
  directory, which is where the desktop app keeps the folder it generates stubs
  into. It is deliberately *not* a folder in the checkout or in `/tmp`: a
  deployment sets the variable, and a developer's scripts should not be one
  `git status` away from being committed.
  """
  @spec dir() :: Path.t()
  def dir do
    case Application.get_env(:confluence_phx_mirror, :plugins_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _unset -> Path.join(data_home(), "plugins")
    end
  end

  defp data_home, do: :filename.basedir(:user_data, "confluence_phx_mirror") |> to_string()

  @doc """
  Whether this copy of the application may write into the plugins folder.

  True where the folder is the operator's own — the desktop app and a checkout in
  development — and false everywhere else. A hosted mirror reads the folder its
  deployment shipped and nothing else: a button that generates files into a
  server's disk is a button nobody can see the result of, on a machine nobody is
  sitting at.
  """
  @spec local_files?() :: boolean()
  def local_files?, do: Application.get_env(:confluence_phx_mirror, :local_files, false)

  @doc """
  What a script is told about the page it is rewriting.

  String keys, because a script is the deployment's code and should not have to
  learn our names — and every seam tells it the same four facts, so a script
  written for one hook runs in the others.
  """
  @spec page_facts(map() | nil) :: map()
  def page_facts(page) do
    %{
      "space_key" => space_key(page),
      "confluence_id" => field(page, :confluence_id),
      "title" => field(page, :title),
      "source_url" => field(page, :external_url)
    }
  end

  # A mirrored page knows its space by id; the key is on the space. A page loaded
  # with its space says so, and one loaded alone leaves the key out rather than
  # guessing.
  defp space_key(%{space: %{key: key}}) when is_binary(key), do: key
  defp space_key(page), do: field(page, :space_key) || field(page, :key)

  defp field(%{} = page, key), do: Map.get(page, key)
  defp field(_no_page, _key), do: nil

  @doc """
  Reads the folder now, replacing what was loaded before.

  Called at boot with no argument, and callable again for a deployment that
  added a plugin without restarting. An explicit `folder` is for a caller that
  knows where the scripts are — a test emptying the set, a diagnostic reading a
  folder the application is not configured for. A missing folder is an empty set
  of scripts, not an error.
  """
  @spec load(Path.t() | nil) :: :ok
  def load(folder \\ nil) do
    folder = folder || dir()
    scripts = discover(folder)
    :persistent_term.put(@key, scripts)
    log(scripts, folder)
    :ok
  end

  @doc "The scripts loaded now, in the order they run."
  @spec scripts() :: [script()]
  def scripts, do: :persistent_term.get(@key, [])

  @doc """
  A digest of the scripts loaded now — the version of "what a page becomes".

  Everything that *caches* a converted page has to be keyed by this: two runs
  with the same page body and different scripts do not produce the same
  Markdown, and a cache keyed by the body alone would serve the old text after a
  script changed. It is order-independent (plugin, hook and source are sorted
  before hashing) and stable across reloads of the same folder, so re-reading an
  unchanged folder does not invalidate anything.
  """
  @spec fingerprint() :: String.t()
  def fingerprint do
    scripts()
    |> Enum.map(&{&1.plugin, &1.hook, &1.source})
    |> Enum.sort()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @doc """
  Runs the `html` scripts over a page's HTML, in order.

  The answer is the text the next step should see: a script that fails leaves
  the text it was given in place, so this never raises and never returns
  anything but a string.
  """
  @spec html(String.t(), map(), keyword()) :: String.t()
  def html(html, page, opts \\ []) when is_binary(html) do
    run("html", html, page, opts)
  end

  @doc "Runs the `markdown` scripts over exported Markdown, in order."
  @spec markdown(String.t(), map(), keyword()) :: String.t()
  def markdown(markdown, page, opts \\ []) when is_binary(markdown) do
    run("markdown", markdown, page, opts)
  end

  @doc """
  Asks the `macro` scripts to draw a macro; the first answer wins.

  `nil` says the script has no opinion about this macro, which is what a script
  about one macro name answers for every other. Nothing answered is `nil`, and
  the caller keeps whatever it would have drawn.
  """
  @spec macro(String.t(), map(), map(), keyword()) :: String.t() | nil
  def macro(name, attrs, page, opts \\ []) do
    bindings = bindings("macro", %{"name" => name, "attrs" => attrs}, page)

    Enum.reduce_while(hook("macro", opts), nil, fn script, _none ->
      case evaluate(script, bindings, opts) do
        {:ok, %Dune.Success{value: html}} when is_binary(html) -> {:halt, html}
        {:ok, _no_opinion} -> {:cont, nil}
        {:error, reason} -> {:cont, failed(script, reason)}
      end
    end)
  end

  @doc """
  Runs one draft script — a script that is not in the folder — and reports
  everything it produced, including why it failed.

  This is the difference between a run and a preview. `html/3`, `markdown/3` and
  `macro/4` swallow a failed script on purpose: a mirror keeps drawing. A person
  typing a script in the playground needs the opposite — the error, the printed
  output, and the value it answered — because they are about to decide whether to
  keep it.

  The bindings are built by the same function the run uses, so a draft is tried
  on exactly the inputs it would get in place.

  Returns `{:ok, %{value: term, inspected: String.t(), stdio: String.t(), ms: integer}}`,
  or `{:error, %{type: atom, message: String.t(), stdio: String.t(), ms: integer}}` —
  where `stdio` on a failure is the compiler's own explanation, when it gave one.

  The evaluation is bounded twice: Dune stops the script at the budget in
  `limits/0`, and the call itself is given a little more than that before it
  answers `:timeout`. A script cannot therefore hold the process that asked —
  which in the playground is the page a person is looking at.
  """
  @spec preview(String.t(), term(), map() | nil, String.t(), keyword()) ::
          {:ok, map()} | {:error, map()}
  def preview(hook_name, input, page, source, opts \\ []) do
    script = %{plugin: "draft", hook: hook_name, path: "(draft)", source: source}
    started = System.monotonic_time(:millisecond)
    timeout = Keyword.get(opts, :timeout, limits().timeout_ms)

    case bounded(
           fn -> evaluate(script, bindings(hook_name, input, page), timeout: timeout) end,
           timeout
         ) do
      {:ok, %Dune.Success{} = success} ->
        {:ok,
         %{
           value: success.value,
           inspected: success.inspected,
           stdio: success.stdio,
           ms: elapsed(started)
         }}

      {:error, %Dune.Failure{} = failure} ->
        {:error,
         %{
           type: failure.type,
           message: failure.message,
           stdio: failure.stdio,
           ms: elapsed(started)
         }}
    end
  end

  # The belt beside Dune's braces. Dune enforces the budget on the process it
  # evaluates in; this bounds the call as a whole, so a sandbox that stopped
  # answering is a failure the caller can show rather than a request that never
  # returns. `async_nolink` on purpose: an evaluation that dies must not take the
  # process displaying it down with it.
  defp bounded(fun, timeout) do
    task = Task.Supervisor.async_nolink(ConfluencePhxMirror.Export.TaskSupervisor, fun)

    case Task.yield(task, timeout + @grace) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, %Dune.Failure{type: :host, message: "the sandbox stopped (#{inspect(reason)})"}}

      nil ->
        {:error,
         %Dune.Failure{type: :timeout, message: "the script did not stop within #{timeout} ms"}}
    end
  end

  defp elapsed(started), do: System.monotonic_time(:millisecond) - started

  # ---------------------------------------------------------------------------
  # Running
  # ---------------------------------------------------------------------------

  defp run(hook_name, input, page, opts) do
    Enum.reduce(hook(hook_name, opts), input, fn script, current ->
      case evaluate(script, bindings(hook_name, current, page), opts) do
        {:ok, %Dune.Success{value: value}} when is_binary(value) ->
          value

        {:ok, _no_opinion} ->
          current

        {:error, reason} ->
          # The text this script was given goes on to the next one: a page
          # drawn as the site describes it beats a page not drawn at all.
          failed(script, reason)
          current
      end
    end)
  end

  # One builder for the run and for the playground's preview, so "the inputs a
  # script gets" is a fact about this function rather than a copy of it.
  defp bindings("html", input, page), do: [html: input, page: page]
  defp bindings("markdown", input, page), do: [markdown: input, page: page]
  defp bindings("macro", input, page), do: [macro: input, page: page]

  defp hook(name, opts) do
    scripts =
      case Keyword.fetch(opts, :scripts) do
        {:ok, scripts} -> scripts
        :error -> scripts()
      end

    Enum.filter(scripts, &(&1.hook == name))
  end

  # The inputs are written into the source rather than passed through a session:
  # `Dune` evaluates a string, so a value it should see is a literal it can read.
  # `inspect/1` is the escaper — a title with a quote in it is a quote in a
  # literal, not the end of one.
  defp evaluate(script, bindings, opts) do
    preamble = preamble(bindings)

    case Dune.eval_string(preamble <> script.source, dune_opts(opts)) do
      %Dune.Success{} = success -> {:ok, success}
      %Dune.Failure{} = failure -> {:error, failure(preamble, failure)}
    end
  rescue
    # A script long enough to pass `max_length` in the parser's own accounting,
    # or an `inspect/1` that cannot render a value, is still a lost rewriting.
    error -> {:error, %Dune.Failure{type: :host, message: Exception.message(error)}}
  end

  defp preamble(bindings) do
    Enum.map_join(bindings, "\n", fn {name, value} ->
      "#{name} = #{inspect(value, limit: :infinity, printable_limit: :infinity)}\n"
    end) <> "\n"
  end

  # A compile error whose only message is "errors have been logged" is no use to
  # the person who wrote the script: Dune puts the compiler's own words in
  # `stdio`, and they say what is actually wrong ("undefined variable \"map\"").
  # Their line numbers count from the top of the *whole* source, which starts with
  # lines this module wrote to put the inputs in scope — so the count of those
  # lines comes off, and a person counting lines in the box lands on the line that
  # is wrong.
  defp failure(preamble, %Dune.Failure{} = failure) do
    # One per newline: the lines that stand above the script's first line.
    offset = length(String.split(preamble, "\n")) - 1
    %{failure | stdio: own_lines(failure.stdio, offset)}
  end

  defp own_lines(stdio, offset) do
    Regex.replace(~r/nofile:(\d+)/, stdio, fn _, line ->
      case String.to_integer(line) - offset do
        own when own > 0 -> "line #{own}"
        _in_the_preamble -> "the inputs"
      end
    end)
  end

  @doc """
  The budgets a script runs under, in the words the help screen shows.

  A deployment sets them under `config :confluence_phx_mirror, :plugin_limits`
  (`CM_PLUGIN_TIMEOUT_MS`, `CM_PLUGIN_MAX_LENGTH`, `CM_PLUGIN_MAX_REDUCTIONS` in
  the environment); the attributes here are the defaults. `dune_opts/1`
  and `preview/5` read this function, so the numbers a person is shown are the
  numbers a run applies.
  """
  @spec limits() :: %{
          timeout_ms: pos_integer(),
          max_length: pos_integer(),
          max_reductions: pos_integer()
        }
  def limits do
    config = Application.get_env(:confluence_phx_mirror, :plugin_limits, [])

    %{
      timeout_ms: Keyword.get(config, :timeout_ms, @default_timeout),
      max_length: Keyword.get(config, :max_length, @max_length),
      max_reductions: Keyword.get(config, :max_reductions, @max_reductions)
    }
  end

  defp dune_opts(opts) do
    budgets = limits()

    [
      allowlist: ConfluencePhxMirror.Plugins.Allowlist,
      timeout: Keyword.get(opts, :timeout, budgets.timeout_ms),
      max_length: budgets.max_length,
      max_reductions: budgets.max_reductions,
      max_heap_size: 5_000_000
    ]
  end

  # Logged, not raised: one plugin's mistake must not be the deployment's.
  defp failed(script, %Dune.Failure{} = failure) do
    Logger.warning(
      "plugin #{script.plugin} failed in #{script.hook} (#{failure.type}): " <>
        "#{failure.message}" <> said(failure.stdio) <> " — the page was kept as it was"
    )

    nil
  end

  defp said(""), do: ""
  defp said(stdio), do: " — " <> String.trim(stdio)

  # ---------------------------------------------------------------------------
  # Reading the folder
  # ---------------------------------------------------------------------------

  defp discover(folder) do
    if File.dir?(folder), do: scripts_in(folder), else: []
  end

  defp scripts_in(folder) do
    for plugin <- plugin_dirs(folder),
        hook_name <- @hooks,
        path <- script_paths(plugin, hook_name),
        do: script(Path.basename(plugin), hook_name, path, folder)
  end

  defp script(plugin, hook_name, path, folder) do
    %{plugin: plugin, hook: hook_name, path: path, source: read(path, folder)}
  end

  # A plugin is a folder; a stray file beside them is not one, and is reported
  # rather than ignored — it is almost always a plugin somebody dropped one
  # level too high.
  defp plugin_dirs(dir) do
    dir
    |> File.ls!()
    |> Enum.sort()
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.filter(&File.dir?/1)
  end

  defp script_paths(plugin, hook_name) do
    folder = Path.join(plugin, hook_name)

    if File.dir?(folder) do
      folder
      |> File.ls!()
      |> Enum.sort()
      |> Enum.filter(&String.ends_with?(&1, ".exs"))
      |> Enum.map(&Path.join(folder, &1))
    else
      []
    end
  end

  # A script is read from below the folder it was found in and nowhere else. The
  # path is built here from names `File.ls!/1` returned, so this is an invariant
  # rather than a guard against the caller — said out loud because it is the one
  # place this module touches the file system with a computed path.
  #
  # The root is the folder being read, not `dir/0`: `load("examples/plugins")` is
  # a caller saying which folder it means, and a script read against the
  # configured folder instead would come back empty.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path, folder) do
    if below?(path, folder) do
      case File.read(path) do
        {:ok, source} ->
          source

        {:error, reason} ->
          Logger.warning("plugin script #{path} could not be read (#{reason})")
          ""
      end
    else
      Logger.warning("plugin script #{path} is outside #{folder} and was not read")
      ""
    end
  end

  defp below?(path, folder) do
    # `Path.join(folder, "")` is the folder with the platform's separator on the
    # end, so `/a/plugins-extra` is not read as being inside `/a/plugins`.
    String.starts_with?(Path.expand(path), Path.join(Path.expand(folder), ""))
  end

  defp log([], folder), do: Logger.info("no plugins: #{folder} has none")

  defp log(scripts, folder) do
    names = scripts |> Enum.map(& &1.plugin) |> Enum.uniq() |> Enum.sort()

    Logger.info(
      "#{length(names)} plugin(s) from #{folder}: " <>
        Enum.map_join(names, ", ", fn name ->
          hooks =
            scripts
            |> Enum.filter(&(&1.plugin == name))
            |> Enum.map(& &1.hook)
            |> Enum.frequencies()
            |> Enum.sort()
            |> Enum.map_join(" ", fn {hook_name, count} -> "#{count}×#{hook_name}" end)

          "#{name} (#{hooks})"
        end)
    )
  end
end
