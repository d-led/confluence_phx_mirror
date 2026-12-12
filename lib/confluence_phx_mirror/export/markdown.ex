defmodule ConfluencePhxMirror.Export.Markdown do
  @moduledoc """
  Converts a mirrored `export_view` body to Markdown.

  This is an export, not a renderer: it targets the structures Confluence puts
  in a page — headings, lists, tables, code blocks, panels, expands, links and
  images. Anything it does not understand is kept as its text, so nothing a
  reader can see disappears from the export.

  `ctx` carries the relative-path maps so links between exported pages and
  attachment links stay inside the archive:

    * `:page_files` – `%{confluence_id => "Space/Page/Page.md"}`
    * `:current_folder` – folder of the page being converted
    * `:attachments` – `%{"/attachments/..." => "attachments/file.ext"}`
  """

  alias ConfluencePhxMirror.Export.Fragment
  alias ConfluencePhxMirror.Plugins

  @doc "Converts an HTML fragment to Markdown."
  @spec from_html(String.t() | nil, map()) :: String.t()
  def from_html(html, ctx \\ %{})

  def from_html(nil, _ctx), do: ""
  def from_html("", _ctx), do: ""

  def from_html(html, ctx) when is_binary(html) do
    page = Plugins.page_facts(Map.get(ctx, :page))

    html
    |> Plugins.html(page)
    |> Floki.parse_fragment!()
    |> blocks(ctx)
    |> String.trim()
    |> Kernel.<>("\n")
    |> Plugins.markdown(page)
  end

  # What a plugin is told about the page it is rewriting: the facts an export
  # has in hand, under string keys so a script reads them without learning our
  # names. A caller converting a body it holds alone (the MCP server) has no
  # page, and a script that does not need one never looks.

  # ---------------------------------------------------------------------------
  # Blocks
  # ---------------------------------------------------------------------------

  defp blocks(nodes, ctx) do
    nodes
    |> Enum.reject(&hidden?/1)
    |> Enum.map_join("", &block(&1, ctx))
  end

  # `aria-hidden` says a thing is drawn rather than read: the scale above a
  # roadmap, the column of digits beside a numbered code block. A screen reader
  # skips it, so a text export does too — copied in, the gutter read "1 2 3" and
  # then the code.
  defp hidden?({_tag, attrs, _kids}) do
    case List.keyfind(attrs, "aria-hidden", 0) do
      {_name, "true"} -> true
      _not_hidden -> false
    end
  end

  defp hidden?(_node), do: false

  # A `{tag, class}` wrapper around its children, a void tag printed whole, a
  # container whose own markup says nothing (a figure's picture and caption are
  # what it says), or `:inline` for a tag drawn as its words.
  @shells ~w(ul ol pre blockquote table hr br details img)
  @containers ~w(div section article header footer main figure)
  @inline_tags ~w(span strong b em i code a u s del)

  defp block({"h" <> level, _attrs, kids}, ctx) when level in ~w(1 2 3 4 5 6) do
    "\n" <> String.duplicate("#", String.to_integer(level)) <> " " <> inline(kids, ctx) <> "\n\n"
  end

  defp block({"p", _attrs, kids}, ctx), do: inline(kids, ctx) <> "\n\n"
  defp block({tag, attrs, kids}, ctx) when tag in @shells, do: shell(tag, attrs, kids, ctx)

  defp block({tag, _attrs, kids}, ctx) when tag in @containers, do: blocks(kids, ctx)

  defp block({"figcaption", _attrs, kids}, ctx), do: "\n" <> inline(kids, ctx) <> "\n\n"

  defp block({tag, _attrs, kids}, ctx) when tag in @inline_tags,
    do: inline([{tag, [], kids}], ctx)

  defp block(text, _ctx) when is_binary(text), do: escape(String.trim(text))
  defp block(_node, _ctx), do: ""

  defp shell("ul", _attrs, items, ctx), do: list(items, ctx, "- ")
  defp shell("ol", _attrs, items, ctx), do: list(items, ctx, "1. ")
  defp shell("pre", attrs, kids, _ctx), do: code_block(attrs, kids)
  defp shell("blockquote", _attrs, kids, ctx), do: quote_block(blocks(kids, ctx))
  defp shell("table", attrs, kids, ctx), do: table({"table", attrs, kids}, ctx)
  defp shell("hr", _attrs, _kids, _ctx), do: "\n---\n\n"
  defp shell("br", _attrs, _kids, _ctx), do: "  \n"
  defp shell("details", _attrs, kids, ctx), do: details(kids, ctx)
  defp shell("img", attrs, _kids, ctx), do: image(attrs, ctx) <> "\n\n"

  # ---------------------------------------------------------------------------
  # Lists
  # ---------------------------------------------------------------------------

  defp list(items, ctx, marker) do
    rendered =
      items
      |> Enum.filter(&match?({"li", _, _}, &1))
      |> Enum.map_join("\n", fn {"li", _, kids} ->
        {nested, rest} = Enum.split_with(kids, &nested_list?/1)

        text =
          rest
          |> inline(ctx)
          |> String.trim()

        indent(marker <> text, nested, ctx)
      end)

    "\n" <> rendered <> "\n\n"
  end

  defp nested_list?({tag, _, _}) when tag in ["ul", "ol"], do: true
  defp nested_list?(_node), do: false

  defp indent(line, [], _ctx), do: line

  defp indent(line, nested, ctx) do
    nested_text =
      nested
      |> Enum.map_join("", fn node ->
        node
        |> block(ctx)
        |> String.trim_trailing()
        |> then(&("\n" <> &1))
      end)
      |> prefix_lines("  ")

    line <> nested_text
  end

  defp prefix_lines(text, prefix) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ""
      line -> prefix <> line
    end)
  end

  defp quote_block(text) do
    text
    |> String.trim_trailing()
    |> prefix_lines("> ")
    |> Kernel.<>("\n\n")
  end

  # ---------------------------------------------------------------------------
  # Code
  # ---------------------------------------------------------------------------

  defp code_block(attrs, kids) do
    source = kids |> Floki.text() |> String.trim_trailing()
    fence = if String.contains?(source, "```"), do: "````", else: "```"
    "\n" <> fence <> language(attrs) <> "\n" <> source <> "\n" <> fence <> "\n\n"
  end

  defp language(attrs) do
    params = attr(attrs, "data-syntaxhighlighter-params") || ""
    class = attr(attrs, "class") || ""

    case Regex.run(~r/brush:\s*([^;]+)/i, params) do
      [_, brush] ->
        brush |> String.trim() |> String.downcase()

      nil ->
        case Regex.run(~r/language-([\w+-]+)/, class) do
          [_, language] -> language
          nil -> ""
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Tables
  # ---------------------------------------------------------------------------

  defp table({"table", _, _} = node, ctx) do
    rows =
      node
      |> Floki.find("tr")
      |> Enum.map(&table_row(&1, ctx))
      |> Enum.reject(&(&1 == []))

    case rows do
      [] ->
        ""

      [header | body] ->
        "\n"
        |> Kernel.<>(row(header))
        |> Kernel.<>(separator(length(header)))
        |> Kernel.<>(Enum.map_join(body, "", &row/1))
        |> Kernel.<>("\n")
    end
  end

  defp table_row({"tr", _, cells}, ctx) do
    cells
    |> Enum.filter(&match?({tag, _, _} when tag in ["th", "td"], &1))
    |> Enum.map(fn {_tag, _attrs, kids} ->
      kids |> inline(ctx) |> String.trim() |> String.replace("|", "\\|")
    end)
  end

  defp table_row(_other, _ctx), do: []

  defp row(cells), do: "| " <> Enum.join(cells, " | ") <> " |\n"
  defp separator(count), do: "| " <> Enum.map_join(1..count, " | ", fn _ -> "---" end) <> " |\n"

  # ---------------------------------------------------------------------------
  # Expands and images
  # ---------------------------------------------------------------------------

  defp details(kids, ctx) do
    summary =
      case Floki.find(kids, "summary") do
        [node | _] -> node |> Floki.text() |> String.trim()
        [] -> "Details"
      end

    body =
      kids
      |> Enum.reject(&match?({"summary", _, _}, &1))
      |> blocks(ctx)
      |> String.trim()

    "\n**" <> escape(summary) <> "**\n\n" <> body <> "\n\n"
  end

  defp image(attrs, ctx) do
    src = resolve(attr(attrs, "src"), ctx)
    alt = attr(attrs, "alt") || ""
    "![" <> escape(alt) <> "](" <> src <> ")"
  end

  # ---------------------------------------------------------------------------
  # Inline
  # ---------------------------------------------------------------------------

  defp inline(nodes, ctx), do: nodes |> inline_nodes(ctx) |> String.trim()

  defp inline_nodes(nodes, ctx) when is_list(nodes),
    do: Enum.map_join(nodes, "", &inline_node(&1, ctx))

  defp inline_node({tag, attrs, kids}, ctx), do: inline_tag(tag, attrs, kids, ctx)
  defp inline_node(text, _ctx) when is_binary(text), do: collapse(text)
  defp inline_node(_node, _ctx), do: ""

  defp inline_tag(tag, _attrs, kids, ctx) when tag in ~w(strong b em i),
    do: emphasis(tag) <> inline_nodes(kids, ctx) <> emphasis(tag)

  defp inline_tag("code", _attrs, kids, _ctx), do: "`" <> Floki.text(kids) <> "`"
  defp inline_tag("br", _attrs, _kids, _ctx), do: "  \n"
  defp inline_tag("img", attrs, _kids, ctx), do: image(attrs, ctx)
  defp inline_tag("a", attrs, kids, ctx), do: inline_link(attrs, kids, ctx)
  defp inline_tag(_tag, _attrs, kids, ctx), do: inline_nodes(kids, ctx)

  defp emphasis(tag) when tag in ~w(strong b), do: "**"
  defp emphasis(_italic), do: "*"

  defp inline_link(attrs, kids, ctx) do
    href = resolve(attr(attrs, "href"), ctx)
    label = kids |> inline_nodes(ctx) |> String.trim()

    case {label, href} do
      {"", _} -> ""
      {label, ""} -> label
      {label, href} -> "[" <> label <> "](" <> href <> ")"
    end
  end

  # Collapses whitespace the way HTML rendering does, but keeps one space
  # between inline siblings.
  defp collapse(text) do
    text
    |> String.replace(~r/[ \t\r\n]+/u, " ")
    |> escape()
  end

  defp escape(text), do: String.replace(text, ~r/([\\`*_\[\]])/u, "\\\\\\1")

  # ---------------------------------------------------------------------------
  # Link resolution
  # ---------------------------------------------------------------------------

  defp resolve(nil, _ctx), do: ""

  defp resolve("", _ctx), do: ""

  defp resolve(href, ctx) do
    cond do
      attachment = attachment_path(href, ctx) -> attachment
      page = page_path(href, ctx) -> page
      site = site_address(href, ctx) -> site
      true -> href
    end
    |> Fragment.keep(href)
  end

  # A mirror path the archive has no file for is an address on a server, and a zip
  # has none — left alone it is a link a reader can press and nothing happens. The
  # site's own address for the same thing is what the sync rewrote into the body,
  # so the export gives it back; with no site named in the context, the words stay
  # and the link goes, which is what the HTML export does with a target it cannot
  # serve.
  defp site_address("/people/" <> rest, ctx),
    do: site_piece(site_prefix(ctx) <> "/people/" <> rest, ctx)

  defp site_address("/labels/" <> rest, ctx),
    do: site_piece(site_prefix(ctx) <> "/label/" <> rest, ctx)

  defp site_address("/spaces/" <> rest, ctx),
    do: site_piece(site_prefix(ctx) <> "/spaces/" <> rest, ctx)

  defp site_address(_href, _ctx), do: nil

  # Where the site keeps its wiki: `/wiki` on Cloud, and nothing at all on a Data
  # Center install, which serves `/spaces/…` and `/download/attachments/…` from its
  # root (or from whatever context path it was deployed at). The address the sync
  # recorded for this page says which — writing `/wiki` into every export sent a
  # DC reader to a path the install does not answer.
  defp site_prefix(ctx) do
    case Map.get(ctx, :source_url) do
      url when is_binary(url) ->
        case URI.parse(url).path do
          "/wiki" <> _rest -> "/wiki"
          _no_prefix -> ""
        end

      _no_site ->
        ""
    end
  end

  defp site_piece(path, ctx) do
    case Map.get(ctx, :source_url) do
      url when is_binary(url) and url != "" -> site_origin(url) <> path
      _no_site -> ""
    end
  end

  defp attachment_path(href, ctx) do
    attachments = Map.get(ctx, :attachments, %{})

    case Map.get(attachments, href) do
      nil ->
        foreign_attachment(href, ctx)

      path ->
        path
    end
  end

  # A mirror attachment path the archive does not carry is another page's file.
  # The page body points at the mirror (the reader opens it there), but a file in
  # a zip has no server behind it, so the export sends the reader back to where
  # the bytes came from instead of to a path that is not in the archive.
  defp foreign_attachment("/attachments/" <> _rest = href, ctx) do
    with [_, owner, name] <- Regex.run(~r{^/attachments/[^/]+/(\d+)/[^/]+/(.+)$}, href),
         origin when is_binary(origin) and origin != "" <- Map.get(ctx, :source_url) do
      prefix = site_prefix(ctx)

      origin
      |> site_origin()
      |> Kernel.<>("#{prefix}/download/attachments/#{owner}/#{name}")
    else
      _ -> Path.basename(href)
    end
  end

  defp foreign_attachment(href, _ctx) do
    if String.starts_with?(href, "/attachments/"), do: Path.basename(href)
  end

  defp site_origin(url) do
    uri = URI.parse(url)
    %{uri | path: nil, query: nil, fragment: nil} |> URI.to_string() |> String.trim_trailing("/")
  end

  defp page_path(href, ctx) do
    case Regex.run(~r{/(?:pages|blog)/(\d+)}, href) do
      [_, id] ->
        files = Map.get(ctx, :page_files, %{})
        folder = Map.get(ctx, :current_folder, "")

        case Map.get(files, String.to_integer(id)) do
          nil -> nil
          target -> relative(target, folder)
        end

      nil ->
        nil
    end
  end

  defp relative(target, folder) do
    Path.relative_to(target, folder || ".")
  end

  defp attr(attrs, name) do
    case List.keyfind(attrs, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end
end
