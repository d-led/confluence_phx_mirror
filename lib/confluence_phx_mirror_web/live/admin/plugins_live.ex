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
       q: "",
       matches: nil,
       page: nil,
       hook: "html",
       macro_name: "",
       macro_attrs: "{}",
       source: "",
       outcome: nil
     )}
  end

  @impl true
  def handle_event("find", %{"q" => q}, socket) do
    matches = search(q)

    # One answer is the page: an operator who typed an id should not then have to
    # click the only thing that matched it.
    {:noreply,
     assign(socket,
       q: q,
       matches: matches,
       page: only(matches) || socket.assigns.page,
       outcome: nil
     )}
  end

  def handle_event("pick", %{"id" => id}, socket) do
    case Mirror.find_page(String.to_integer(id)) do
      {:ok, page} ->
        {:noreply, assign(socket, page: page, matches: nil, outcome: nil)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "That page is not in the mirror.")}
    end
  end

  def handle_event("hook", %{"hook" => hook}, socket) when hook in ["html", "markdown", "macro"],
    do: {:noreply, assign(socket, hook: hook, outcome: nil)}

  def handle_event("macro", params, socket) do
    {:noreply,
     assign(socket,
       macro_name: params["macro_name"] || socket.assigns.macro_name,
       macro_attrs: params["macro_attrs"] || socket.assigns.macro_attrs,
       outcome: nil
     )}
  end

  # The draft is the textarea; a file from the folder is only ever *read* into it,
  # so trying a configured script never edits the deployment's folder from here.
  # Editing the draft drops the answer below it: a box that keeps showing the
  # previous script's output beside a changed script is a box that lies.
  def handle_event("source", %{"source" => source}, socket),
    do: {:noreply, assign(socket, source: source, outcome: nil)}

  def handle_event("load_script", %{"path" => path}, socket) do
    case Enum.find(socket.assigns.scripts, &(&1.path == path)) do
      nil -> {:noreply, put_flash(socket, :error, "That script is no longer in the folder.")}
      script -> {:noreply, assign(socket, source: script.source, hook: script.hook, outcome: nil)}
    end
  end

  def handle_event("reload", _params, socket) do
    Plugins.load()

    {:noreply,
     socket
     |> assign(scripts: Plugins.scripts())
     |> put_flash(:info, "The folder was read again.")}
  end

  def handle_event("evaluate", %{"source" => source}, socket) do
    case draft(socket.assigns, source) do
      {:ok, outcome} -> {:noreply, assign(socket, outcome: outcome, source: source)}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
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

  defp search(""), do: []

  defp search(term) do
    # A page is found the way an operator remembers it: its id, or words from its
    # title.
    case Integer.parse(String.trim(term)) do
      {id, ""} -> existing(id)
      _words -> Mirror.pages_named_like(term, 10)
    end
  end

  defp only([page]), do: page
  defp only(_none_or_several), do: nil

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
        </:actions>
      </.admin_header>

      <div class="mt-4 grid gap-4 lg:grid-cols-[20rem_1fr]">
        <section class="rounded-xl border border-base-300/70 bg-base-100 p-4">
          <h2 class="text-sm font-semibold">In the folder</h2>
          <p class="mt-1 break-all text-xs text-base-content/70">{@folder}</p>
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
          <.page_picker page={@page} matches={@matches} />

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
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :page, :any, default: nil
  attr :matches, :any, default: nil

  defp page_picker(assigns) do
    ~H"""
    <form
      phx-change="find"
      phx-submit="find"
      id="find-page"
      class="rounded-xl border border-base-300/70 bg-base-100 p-4"
    >
      <label class="block text-xs font-medium">
        Try it on a page — an id, or words from its title
        <input
          type="text"
          name="q"
          id="page-query"
          value=""
          class="mt-1 block w-full rounded-lg border border-base-300/70 bg-base-100 px-2 py-1.5 text-sm"
        />
      </label>
      <p :if={@page} class="mt-2 text-xs">
        <span class="font-medium">{@page.title}</span>
        <span class="text-base-content/60">· id {@page.confluence_id} · {space_key(@page)}</span>
      </p>
      <ul :if={@matches && @matches != [] && @page == nil} class="mt-2 space-y-1">
        <li :for={match <- @matches} class="text-xs">
          <button
            type="button"
            phx-click="pick"
            phx-value-id={match.confluence_id}
            class="rounded px-1.5 py-0.5 text-left text-primary hover:underline"
          >
            {match.title} <span class="text-base-content/60">· id {match.confluence_id}</span>
          </button>
        </li>
      </ul>
      <p :if={@matches == []} class="mt-2 text-xs text-base-content/70">
        No page in the mirror answers that — try its Confluence id.
      </p>
    </form>
    """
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
        <pre
          id="playground-input"
          phx-no-curly-interpolation
          class="mt-2 max-h-64 overflow-auto whitespace-pre-wrap break-words rounded-lg bg-base-200/60 p-3 font-mono text-[11px]"
        ><%= input_text(@outcome) %></pre>
      </section>

      <section class="rounded-xl border border-base-300/70 bg-base-100 p-4">
        <div class="flex items-baseline justify-between gap-3">
          <h2 class="text-sm font-semibold">What it answered</h2>
          <span class="text-xs text-base-content/60">{status(@outcome)}</span>
        </div>
        <pre
          id="playground-output"
          phx-no-curly-interpolation
          class={[
            "mt-2 max-h-96 overflow-auto whitespace-pre-wrap break-words rounded-lg p-3 font-mono text-[11px]",
            if(match?({:error, _}, @outcome.result),
              do: "bg-error/10 text-error-content",
              else: "bg-base-200/60"
            )
          ]}
        ><%= Playground.shown(@outcome) %></pre>
        <pre
          :if={stdio(@outcome) != ""}
          phx-no-curly-interpolation
          class="mt-2 max-h-48 overflow-auto whitespace-pre-wrap rounded-lg border border-base-300/70 p-3 font-mono text-[11px]"
        ><%= stdio(@outcome) %></pre>
      </section>
    </div>
    """
  end

  defp hook_note("html"),
    do: "Rewrites a page's HTML before it becomes Markdown. Floki is in scope."

  defp hook_note("markdown"), do: "Rewrites the Markdown after the conversion."
  defp hook_note("macro"), do: "Draws one macro; answering nil declines it."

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
