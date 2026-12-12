defmodule ConfluencePhxMirrorWeb.Admin.PluginsLive do
  @moduledoc """
  The deployment's own scripts, and a place to try one before trusting it.

  Two questions live here, and the page answers the second with the first: *what
  is in the folder now* — every plugin, its hooks, its files — and *what would a
  draft do to this page*.

  The playground is deliberately not a separate evaluator. It hands a draft to
  `ConfluencePhxMirror.Plugins.Playground`, which builds the input with the same
  code the run uses and calls the same sandbox, so what the box shows is what the
  sync would do — including the error, which a real run swallows on purpose.
  """

  use ConfluencePhxMirrorWeb, :live_view

  import ConfluencePhxMirrorWeb.AdminComponents
  import ConfluencePhxMirrorWeb.Code, only: [code_block: 1, documentation: 1]
  import ConfluencePhxMirrorWeb.UIComponents, only: [searchable_select: 1]

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Plugins
  alias ConfluencePhxMirror.Plugins.Playground
  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Plugins",
       folder: Plugins.dir(),
       scripts: Plugins.scripts(),
       help: Playground.help(),
       local_files?: Plugins.local_files?(),
       functions: [],
       function_query: "",
       function_doc: nil,
       q: "",
       matches: nil,
       page: nil,
       hook: "html",
       macro_name: "",
       macro_attrs: "{}",
       source: Playground.starter("html"),
       starter: :log_and_pass,
       outcome: nil
     )}
  end

  # Typing narrows the list; it does not change what the playground is pointed
  # at. Confirming does — the rule every assisted selector on the site follows.
  @impl true
  # Three areas: choosing a page, writing in the playground, and running what
  # was written. Each area's clauses are its own table.
  @finder_events ~w(find confirm-page pick)
  @editor_events ~w(functions document close-document hook macro source load_script)
  @run_events ~w(stubs reload evaluate)

  def handle_event(event, params, socket) when event in @finder_events,
    do: finder_event(event, params, socket)

  def handle_event(event, params, socket) when event in @editor_events,
    do: editor_event(event, params, socket)

  def handle_event(event, params, socket) when event in @run_events,
    do: run_event(event, params, socket)

  defp finder_event("find", %{"q" => q}, socket),
    do: {:noreply, assign(socket, q: q, matches: search(q))}

  defp finder_event("confirm-page", %{"q" => q}, socket),
    do: {:noreply, confirm_page(socket, q)}

  defp finder_event("pick", %{"id" => id}, socket),
    do: {:noreply, pick_page(socket, id)}

  # The help panel's search: type `find` and see that `Floki.find/2` exists,
  # because a module list alone does not tell anybody what to write next.
  defp editor_event("functions", %{"query" => query}, socket),
    do: {:noreply, assign(socket, function_query: query, functions: Playground.functions(query))}

  # A signature is not an explanation. The modal shows the function's own
  # documentation and types, read from the module the sandbox is running.
  defp editor_event("document", %{"subject" => subject}, socket),
    do: {:noreply, assign(socket, function_doc: document(subject))}

  defp editor_event("close-document", _params, socket),
    do: {:noreply, assign(socket, function_doc: nil)}

  defp editor_event("hook", %{"hook" => hook}, socket)
       when hook in ["html", "markdown", "macro"],
       do: {:noreply, swap_draft(socket, hook)}

  defp editor_event("macro", params, socket),
    do: {:noreply, remember_macro(socket, params)}

  # The draft is the textarea; a file from the folder is only ever *read* into it,
  # so trying a configured script never edits the deployment's folder from here.
  # Editing the draft drops the answer below it: a box that keeps showing the
  # previous script's output beside a changed script is a box that lies.
  defp editor_event("source", %{"source" => source}, socket),
    do: {:noreply, assign(socket, source: source, starter: :edited, outcome: nil)}

  defp editor_event("load_script", %{"path" => path}, socket),
    do: {:noreply, load_script(socket, path)}

  # Only where the folder is the operator's own: a hosted mirror does not write
  # into its own disk, and a button that did would be one nobody could see the
  # result of.
  defp run_event("stubs", _params, %{assigns: %{local_files?: false}} = socket),
    do: {:noreply, put_flash(socket, :error, "This instance does not write into its folder.")}

  defp run_event("stubs", _params, socket), do: {:noreply, generate_stubs(socket)}
  defp run_event("reload", _params, socket), do: {:noreply, read_again(socket)}

  defp run_event("evaluate", %{"source" => source}, socket),
    do: {:noreply, evaluate(socket, source)}

  defp confirm_page(socket, q) do
    case search(q) do
      [page] ->
        assign(socket, q: q, matches: [], page: page, outcome: nil)

      [] ->
        put_flash(socket, :error, "No page in the mirror answers that — try its Confluence id.")

      several ->
        assign(socket, q: q, matches: several)
    end
  end

  defp pick_page(socket, id) do
    case Mirror.find_page(String.to_integer(id)) do
      {:ok, page} ->
        assign(socket, page: page, matches: nil, outcome: nil)

      {:error, :not_found} ->
        put_flash(socket, :error, "That page is not in the mirror.")
    end
  end

  # Text somebody typed is theirs: a hook change leaves it alone. A box still
  # holding the starter gets that hook's own.
  defp swap_draft(%{assigns: %{starter: :edited}} = socket, hook),
    do: assign(socket, hook: hook, outcome: nil)

  defp swap_draft(socket, hook) do
    assign(socket,
      hook: hook,
      source: Playground.starter(hook),
      starter: :log_and_pass,
      outcome: nil
    )
  end

  defp remember_macro(socket, params) do
    assign(socket,
      macro_name: params["macro_name"] || socket.assigns.macro_name,
      macro_attrs: params["macro_attrs"] || socket.assigns.macro_attrs,
      outcome: nil
    )
  end

  defp load_script(socket, path) do
    case Enum.find(socket.assigns.scripts, &(&1.path == path)) do
      nil ->
        put_flash(socket, :error, "That script is no longer in the folder.")

      script ->
        assign(socket,
          source: script.source,
          starter: script.path,
          hook: script.hook,
          outcome: nil
        )
    end
  end

  defp generate_stubs(socket) do
    case Playground.stubs() do
      {:ok, %{written: written, kept: kept}} ->
        Plugins.load()

        socket
        |> assign(scripts: Plugins.scripts())
        |> put_flash(:info, stub_note(socket.assigns.folder, written, kept))

      {:error, {path, reason}} ->
        put_flash(socket, :error, "Could not write #{path} (#{reason}).")
    end
  end

  defp read_again(socket) do
    Plugins.load()

    socket
    |> assign(scripts: Plugins.scripts())
    |> put_flash(:info, "The folder was read again.")
  end

  defp evaluate(socket, source) do
    case draft(socket.assigns, source) do
      {:ok, outcome} -> assign(socket, outcome: outcome, source: source)
      {:error, message} -> put_flash(socket, :error, message)
    end
  end

  # The two ways to press Evaluate with nothing to run, said apart: one is the
  # page nobody chose, the other is the script nobody wrote.
  defp draft(%{page: nil}, _text),
    do: {:error, "Pick a page first — a draft is tried on a real one."}

  defp draft(%{page: page, hook: hook} = assigns, text) do
    if String.trim(text) == "" do
      {:error, "There is no script to run yet."}
    else
      {:ok, Playground.run(hook, page, macro(assigns), text)}
    end
  end

  defp stub_note(folder, [], kept),
    do: "Nothing to write: #{length(kept)} example script(s) already in #{folder}."

  defp stub_note(folder, written, []),
    do: "Wrote #{length(written)} example script(s) under #{folder}/example."

  defp stub_note(folder, written, kept),
    do:
      "Wrote #{length(written)} example script(s) under #{folder}/example, kept " <>
        "#{length(kept)} that were already there."

  defp search(""), do: []

  defp search(term) do
    # A page is found the way an operator remembers it: its id, or words from its
    # title.
    case Integer.parse(String.trim(term)) do
      {id, ""} -> existing(id)
      _words -> Mirror.pages_named_like(term, 10)
    end
  end

  defp existing(id) do
    case Mirror.find_page(id) do
      {:ok, page} -> [page]
      {:error, :not_found} -> []
    end
  end

  # The macro hook's inputs are what the site's storage said the macro is. Typed
  # as JSON because that is the shape the page's parameters have anyway, and a
  # value that is not JSON is shown as empty attrs rather than a crash.
  defp macro(%{hook: "macro"} = assigns) do
    %{"name" => assigns.macro_name, "attrs" => attributes(assigns.macro_attrs)}
  end

  defp macro(_not_the_macro_hook), do: nil

  defp attributes(text) do
    case JSON.decode(text) do
      {:ok, %{} = attrs} -> attrs
      _not_a_map -> %{}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      live={@socket}
      spaces={@spaces}
      last_sync_run={@last_sync_run}
      mirror_name={@mirror_name}
      mirror_url={@mirror_url}
      mirror_host={@mirror_host}
      mirror_source={@mirror_source}
      page_title="Plugins"
      sidebar?={false}
    >
      <:subnav>
        <.admin_nav current={:plugins} />
      </:subnav>

      <.admin_header
        title="Plugins"
        subtitle="Scripts this deployment adds to what a page becomes."
      >
        <:actions>
          <button type="button" phx-click="reload" id="reload-plugins" class="btn btn-outline btn-sm">
            Read the folder again
          </button>
          <button
            :if={@local_files?}
            type="button"
            phx-click="stubs"
            id="generate-stubs"
            class="btn btn-outline btn-sm"
            title={"Writes example/html, example/markdown and example/macro into #{@folder}"}
          >
            Generate example stubs
          </button>
        </:actions>
      </.admin_header>

      <div class="mt-4 grid gap-4 lg:grid-cols-[20rem_1fr]">
        <section class="rounded-xl border border-base-300/70 bg-base-100 p-4">
          <h2 class="text-sm font-semibold">In the folder</h2>
          <p class="mt-1 break-all text-xs text-base-content/70">
            Scripts are read from <code>{@folder}</code>.
          </p>
          <p :if={!@local_files?} class="mt-1 text-xs text-base-content/60">
            This instance does not write into that folder; put scripts there through
            the deployment, or start from <code>examples/plugins</code> in the source.
          </p>
          <p :if={@scripts == []} class="mt-3 text-xs text-base-content/70">
            No scripts yet. A plugin is a folder with an <code>html</code>, <code>markdown</code>
            or <code>macro</code>
            folder inside it — see <code>docs/plugins.md</code>.
          </p>
          <ul id="plugin-scripts" class="mt-3 space-y-1.5">
            <li :for={script <- @scripts} class="text-xs">
              <button
                type="button"
                phx-click="load_script"
                phx-value-path={script.path}
                class="w-full rounded-lg border border-base-300/70 px-2 py-1.5 text-left transition hover:bg-base-200/70"
              >
                <span class="font-medium">{script.plugin}</span>
                <span class="text-base-content/60">· {script.hook} ·</span>
                <span class="text-base-content/60">{Path.basename(script.path)}</span>
              </button>
            </li>
          </ul>
        </section>

        <section class="space-y-4">
          <.page_picker page={@page} matches={@matches} q={@q} />

          <form
            phx-submit="evaluate"
            id="evaluate-form"
            class="space-y-3 rounded-xl border border-base-300/70 bg-base-100 p-4"
          >
            <div class="flex flex-wrap items-end gap-3">
              <label class="text-xs font-medium">
                Hook
                <select
                  name="hook"
                  id="hook"
                  phx-change="hook"
                  class="mt-1 block rounded-lg border border-base-300/70 bg-base-100 px-2 py-1.5 text-sm"
                >
                  <option :for={hook <- Playground.hooks()} value={hook} selected={hook == @hook}>
                    {hook}
                  </option>
                </select>
              </label>
              <p class="max-w-md text-xs text-base-content/70">{hook_note(@hook)}</p>
            </div>

            <div :if={@hook == "macro"} class="flex flex-wrap items-end gap-3">
              <label class="text-xs font-medium">
                Macro name
                <input
                  type="text"
                  name="macro_name"
                  id="macro-name"
                  value={@macro_name}
                  phx-change="macro"
                  class="mt-1 block rounded-lg border border-base-300/70 bg-base-100 px-2 py-1.5 text-sm"
                />
              </label>
              <label class="min-w-64 flex-1 text-xs font-medium">
                Parameters (JSON) <textarea
                  name="macro_attrs"
                  id="macro-attrs"
                  phx-change="macro"
                  rows="2"
                  class="mt-1 block w-full rounded-lg border border-base-300/70 bg-base-100 px-2 py-1.5 font-mono text-xs"
                >{@macro_attrs}</textarea>
              </label>
            </div>

            <p class="text-xs text-base-content/70">
              The script's <strong>last expression</strong>
              is its answer: a string is the
              text that goes on. Anything else is no opinion — the input passes through
              unchanged. A script that fails is skipped the same way, and a <code>macro</code>
              script that fails declines.
              <span :if={@starter == :log_and_pass} class="block text-base-content/60">
                Starting from the log-and-pass-through script that
                <strong>Generate example stubs</strong>
                writes.
              </span>
              <span :if={is_binary(@starter)} class="block text-base-content/60">
                Starting from <code>{@starter}</code>.
              </span>
            </p>

            <label class="block text-xs font-medium">
              Draft script <textarea
                name="source"
                id="source"
                phx-change="source"
                rows="10"
                spellcheck="false"
                class="mt-1 block w-full rounded-lg border border-base-300/70 bg-base-100 px-2 py-1.5 font-mono text-xs"
              >{@source}</textarea>
            </label>

            <button type="submit" id="evaluate" class="btn btn-sm btn-primary">Evaluate</button>
          </form>

          <.result :if={@outcome} outcome={@outcome} />

          <%!-- Below the work: the help is read when a script is refused or
          before the second one is written, not instead of writing the first. --%>
          <.help_panel help={@help} functions={@functions} function_query={@function_query} />
          <.function_doc :if={@function_doc} doc={@function_doc} />
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :doc, :map, required: true

  # A signature is not an explanation: this is the function's own documentation
  # and types, as the module the sandbox is running carries them.
  defp function_doc(assigns) do
    ~H"""
    <div
      id="function-doc"
      role="dialog"
      aria-modal="true"
      aria-label={@doc.subject}
      phx-window-keydown="close-document"
      phx-key="Escape"
      class="fixed inset-0 z-50 flex items-center justify-center bg-base-content/40 p-4"
    >
      <div
        phx-click-away="close-document"
        class="max-h-[80vh] w-full max-w-2xl overflow-auto rounded-xl border border-base-300 bg-base-100 p-5 shadow-xl"
      >
        <!-- Sticky: the subject and the way out stay put while a long manual
             scrolls under them. Esc closes from anywhere; a click outside the
             card closes too, which is what a box over the page invites. -->
        <div class="sticky top-0 z-10 flex items-start justify-between gap-4 bg-base-100 pb-2">
          <h2 class="font-mono text-sm font-semibold">{@doc.subject}</h2>
          <button
            type="button"
            phx-click="close-document"
            id="close-function-doc"
            class="btn btn-ghost btn-xs"
          >
            Close
          </button>
        </div>

        <p :if={@doc[:missing] == :no_docs} class="mt-3 text-xs text-base-content/70">
          This function is callable but was compiled without documentation, so there
          is nothing to quote. Its name and arity are all there is to say.
        </p>
        <p :if={@doc[:missing] == :unknown_function} class="mt-3 text-xs text-base-content/70">
          That is not in the allowlist — a script may not call it.
        </p>

        <pre
          :if={@doc[:signature]}
          class="mt-3 overflow-auto rounded-lg bg-base-200/60 p-3 font-mono text-[11px]"
        >{@doc[:signature]}{if @doc[:spec], do: "
    " <> @doc[:spec], else: ""}</pre>

        <div :if={@doc[:doc]} class="mt-3 space-y-1 text-xs text-base-content/80">
          {documentation(@doc[:doc])}
        </div>
      </div>
    </div>
    """
  end

  attr :help, :map, required: true
  attr :functions, :list, default: []
  attr :function_query, :string, default: ""

  # The page has to say what a script may do, or the only way to find out is to
  # write one and be refused. Everything here is read from what the sandbox
  # enforces (`Playground.help/0`), so it cannot drift from the truth.
  defp help_panel(assigns) do
    ~H"""
    <details id="plugin-help" open class="rounded-xl border border-base-300/70 bg-base-100 p-4">
      <summary class="cursor-pointer text-sm font-semibold">What a script may do</summary>
      <div class="mt-3 space-y-3 text-xs text-base-content/80">
        <table class="w-full text-left">
          <thead class="text-base-content/60">
            <tr>
              <th class="py-1 pr-3 font-medium">hook</th>
              <th class="py-1 pr-3 font-medium">in scope</th>
              <th class="py-1 font-medium">must answer</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={hook <- @help.hooks}>
              <td class="py-0.5 pr-3 font-mono">{hook.name}</td>
              <td class="py-0.5 pr-3 font-mono">{Enum.join(hook.in_scope, ", ")}</td>
              <td class="py-0.5">{hook.answer}</td>
            </tr>
          </tbody>
        </table>

        <div>
          <form phx-change="functions" id="function-search">
            <label class="block text-xs font-medium">
              Which functions? A module name or a function name
              <input
                type="search"
                name="query"
                id="function-query"
                value={@function_query}
                autocomplete="off"
                placeholder="Floki, find, replace"
                class="mt-1 block w-full max-w-sm rounded-lg border border-base-300/70 bg-base-100 px-2 py-1.5 text-xs"
              />
            </label>
          </form>
          <p :if={@functions == []} class="mt-2">
            <span class="font-medium">May call:</span>
            <span class="font-mono text-[11px]">{Enum.join(@help.allowed, ", ")}</span>
          </p>
          <div :if={@functions != []} id="function-results" class="mt-2">
            <p class="font-medium">May call:</p>
            <ul class="mt-1 grid max-h-40 grid-cols-1 gap-x-4 overflow-auto font-mono text-[11px] sm:grid-cols-2">
              <li :for={function <- @functions}>
                <button
                  type="button"
                  phx-click="document"
                  phx-value-subject={function}
                  class="w-full rounded px-1 text-left text-primary transition hover:bg-base-200/70 hover:underline"
                  title="What does it do?"
                >
                  {function}
                </button>
              </li>
            </ul>
          </div>
        </div>
        <p>
          <span class="font-medium">Cannot call:</span>
          <span class="font-mono text-[11px]">{Enum.join(@help.refused, ", ")}</span>
          — no file system, no environment, no network, no other process.
        </p>
        <p>
          <span class="font-medium">Budgets:</span>
          {budget(@help.budgets)}. A script that breaks or overruns is skipped:
          the text it was given goes on unchanged, the next script still runs, and a
          <code>macro</code>
          script that fails simply declines.
        </p>
        <p>
          <code>page</code>
          carries {Enum.join(@help.facts, ", ")}. A draft runs <em>last</em>
          in its hook's chain. The guide is <code>docs/plugins.md</code>,
          and runnable starting points are in <code>examples/plugins</code>.
        </p>
      </div>
    </details>
    """
  end

  defp budget(%{timeout_ms: timeout, max_length: length, max_reductions: reductions}) do
    "#{timeout} ms, at most #{length} characters, #{reductions} reductions"
  end

  attr :page, :any, default: nil
  attr :matches, :any, default: nil
  attr :q, :string, default: ""

  # The site's own find box (`searchable_select`): typing narrows the list,
  # arrow keys walk it, Enter takes the highlighted page — and Enter with a
  # single match takes it. Typing alone never changes what the playground is
  # pointed at, which is the rule every assisted selector here follows.
  defp page_picker(assigns) do
    assigns =
      assign(assigns,
        options: Enum.map(assigns.matches || [], &page_option/1),
        selected: assigns.page && to_string(assigns.page.confluence_id)
      )

    ~H"""
    <div class="rounded-xl border border-base-300/70 bg-base-100 p-4">
      <p :if={@page} class="mb-2 text-xs">
        <span class="font-medium">{@page.title}</span>
        <span class="text-base-content/60">· id {@page.confluence_id} · {space_key(@page)}</span>
      </p>
      <.searchable_select
        id="page-picker"
        name="q"
        query={@q}
        options={@options}
        selected={@selected}
        placeholder="Try it on a page — an id, or words from its title"
        empty="No page in the mirror answers that — try its Confluence id"
        change_event="find"
        submit_event="confirm-page"
        select_event="pick"
        value_param="id"
      />
    </div>
    """
  end

  defp page_option(page) do
    %{
      value: to_string(page.confluence_id),
      label: page.title,
      badge: space_key(page)
    }
  end

  attr :outcome, :map, required: true

  defp result(assigns) do
    ~H"""
    <div id="playground-result" class="space-y-3">
      <section class="rounded-xl border border-base-300/70 bg-base-100 p-4">
        <div class="flex items-baseline justify-between gap-3">
          <h2 class="text-sm font-semibold">What the script was given</h2>
          <span class="text-xs text-base-content/60">{@outcome.hook}</span>
        </div>
        <p class="mt-1 text-xs text-base-content/70">{input_note(@outcome)}</p>
        <.code_block
          id="playground-input"
          text={input_text(@outcome)}
          kind={input_kind(@outcome)}
          class="mt-2 max-h-64 whitespace-pre-wrap break-words font-mono"
        />
      </section>

      <section class="rounded-xl border border-base-300/70 bg-base-100 p-4">
        <div class="flex items-baseline justify-between gap-3">
          <h2 class="text-sm font-semibold">What it answered</h2>
          <span class="text-xs text-base-content/60">{status(@outcome)}</span>
        </div>
        <.code_block
          id="playground-output"
          text={Playground.shown(@outcome)}
          kind={answer_kind(@outcome)}
          class={
            [
              "mt-2 max-h-96 whitespace-pre-wrap break-words font-mono",
              # A failure is marked by the edge beside it, not by a tint the text
              # has to fight: `error-content` is the foreground for a *solid* error
              # background, and on a 10% wash it is unreadable.
              match?({:error, _}, @outcome.result) && "border-l-4 border-error text-base-content"
            ]
          }
        />
        <.code_block
          :if={stdio(@outcome) != ""}
          id="playground-stdio"
          text={stdio(@outcome)}
          class="mt-2 max-h-48 whitespace-pre-wrap border border-base-300/70 font-mono"
        />
      </section>
    </div>
    """
  end

  defp document(subject) do
    case Playground.docs(subject) do
      {:ok, doc} -> doc
      {:error, reason} -> %{subject: subject, missing: reason}
    end
  end

  defp hook_note("html"),
    do: "Rewrites a page's HTML before it becomes Markdown. Floki is in scope."

  defp hook_note("markdown"), do: "Rewrites the Markdown after the conversion."
  defp hook_note("macro"), do: "Draws one macro; answering nil declines it."

  # The input is HTML only for the html hook; a macro's name and parameters are
  # terms, and the converted body is Markdown, which reads as itself.
  defp input_kind(%{hook: "html"}), do: :html
  defp input_kind(%{hook: "macro"}), do: :elixir
  defp input_kind(_markdown), do: :text

  defp answer_kind(%{result: {:error, _failure}}), do: :elixir

  defp answer_kind(%{result: {:ok, %{value: value}}, hook: "html"}) when is_binary(value),
    do: :html

  defp answer_kind(_answer), do: :text

  defp input_note(%{hook: "macro"}),
    do: "The macro's own name and parameters, as the page states them."

  defp input_note(%{hook: "html"}),
    do: "The page's exported HTML after the folder's html scripts — a draft runs last."

  defp input_note(%{hook: "markdown"}),
    do: "The converted Markdown after the folder's markdown scripts — a draft runs last."

  defp input_text(%{input: input}) when is_binary(input), do: input
  defp input_text(%{input: input}), do: inspect(input, pretty: true)

  defp status(%{result: {:ok, %{ms: ms}}}), do: "answered in #{ms} ms"

  defp status(%{result: {:error, %{type: type, ms: ms}}}),
    do: "failed (#{inspect(type)}) in #{ms} ms"

  defp stdio(%{result: {:ok, %{stdio: stdio}}}), do: stdio
  defp stdio(_failed), do: ""

  defp space_key(%{space: %{key: key}}) when is_binary(key), do: key
  defp space_key(_page), do: "space not loaded"
end
