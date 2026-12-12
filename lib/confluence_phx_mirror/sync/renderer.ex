defmodule ConfluencePhxMirror.Sync.Renderer do
  @moduledoc """
  Turns Confluence's `export_view` HTML into mirror-ready HTML.

  Confluence already renders macros in `export_view` (panels, code, expand,
  status, TOC, Jira issues, includes…), so the mirror keeps that markup
  verbatim. What this module changes is exactly the part that must change for
  a mirror:

    * links to mirrored pages become internal mirror links (cross-linking),
    * links to pages that were not mirrored stay absolute back to Confluence,
      so a reader can always open the original,
    * attachment links and images point at the mirrored blob,
    * Confluence's emoticons become the characters they stand for,
    * active content (`script`, event handler attributes, `javascript:` URLs)
      is removed, because the mirror renders third-party HTML.

  Every rewritten link is returned as a link record so the sync can store
  backlinks. The renderer is pure: it never queries the database.
  """

  alias ConfluencePhxMirror.Mirror.URLs
  alias ConfluencePhxMirror.Plugins
  alias ConfluencePhxMirror.Publishing
  alias ConfluencePhxMirror.Sync.{Adf, Embeds, Emoticons, MacroPlaceholder, VendorMacros}
  alias ConfluencePhxMirror.Sync.DynamicContent.Marker

  @type page_ref :: %{space_key: String.t(), confluence_id: integer(), slug: String.t()}

  @type attachment_ref :: %{
          confluence_id: integer(),
          page_confluence_id: integer(),
          space_key: String.t(),
          filename: String.t()
        }

  # What a page needs to be rendered: where it came from, where links should
  # point, and how to resolve a file it does not own. `:page` is accepted and
  # not read — links come from `:pages`, files from `:attachment_lookup` — so a
  # caller holding only the source's DTO (the desktop tool, which renders a body
  # before the row exists) can produce the same markup the server does.
  @doc """
  Which rules drew a body.

  A page is re-read when Confluence's version moves, and never otherwise — but
  a rule that decides how a body is *drawn* can change while the page it drew
  has not changed at all. This number is stored on the page, so raising it
  re-reads every page once, on the next sync, instead of waiting for somebody
  to edit each one.

  Raise it whenever the output changes for a body that is already mirrored.
  """
  @spec revision() :: pos_integer()

  # 2: a decision list keeps the state its export view drops (`Sync.Adf`).
  # 3: a whiteboard or database embed names and links to itself instead of
  #    staying the unknown-macro placeholder the export view carries.
  # 4: a whiteboard is drawn from its document (`Sync.Whiteboard`), or apologises
  #    with a link when it cannot be.
  # 5: a macro's parameters are found wherever it is declared — inside another
  #    macro's body included — so an embed that sat in an excerpt keeps them.
  # 6: the link under a whiteboard or database is a caption, not its address.
  # 7: a drawn whiteboard is a figure whose picture opens a viewer, where it can
  #    be zoomed, panned and saved.
  # 8: a database names the database it embeds instead of saying "a database".
  # 9: a panel draws the icon its storage declares, which the export view drops.
  # 10: a labels list is drawn from the mirror's own labels instead of staying the
  #     widget for a macro Confluence will not expand for a reader.
  # 11: a parameter that names a page, a person or a file carries that name, so an
  #     include finds the page it was pointed at instead of naming none.
  # 12: a user profile names its person and their pages instead of staying the
  #     widget for a macro Confluence will not expand for a reader.
  # 13: an html macro shows the markup it holds, through the sanitiser, instead of
  #     the widget — the body it wraps was being dropped with the placeholder.
  # 14: an undrawn macro is named in words a reader knows ("a tasks report"), not
  #     by the key the page stores.
  # 15: a labels list is the site's four alphabetical columns, not one flat list.
  # 16: the task and decision reports are drawn from the items inside page bodies
  #     instead of staying the widget for a macro Confluence will not expand.
  # 17: a reported task says its words, not the tick Confluence draws beside them.
  # 18: a code block that asks for a gutter gets its line numbers beside it.
  # 19: a contributor's name is the link to their page here, not a dead word.
  # 20: a face is served from the mirror's own blob store, instead of pointing at
  #     the site — which does not serve it, and redirects the reader to Gravatar.
  # 21: a page in a space the deployment publishes names nobody in its body, so
  #     the one copy served to every reader is the stranger's copy.
  # 22: a macro the mirror cannot draw shows what it carried — its own text or
  #     the body it wrapped — instead of dropping it behind the note.
  # 23: `anchor` and `profile-picture` are drawn: the first records the name a
  #     `#link` lands on, the second serves the face the mirror keeps.
  # 24: a panel's icon sits inside its first paragraph, so the panel is the same
  #     height as the one beside it instead of one line taller.
  # 25: a panel an author coloured keeps that colour (it was drawn as the kind an
  #     ADF panel declared, badge and all), a panel with its own glyph drops the
  #     generic badge, and a decision's state is a mark rather than the word the
  #     mirror had been printing.
  # 26: a body that names a space links to the mirror's own space screen when the
  #     mirror holds it, instead of sending the reader to the site.
  # 27: a body's mention of a person is that person's page here, and a label name
  #     is the mirror's label catalogue.
  # 28: a label Confluence scoped to a space (`/wiki/label/KEY/NAME`) is the same
  #     catalogue, and no longer a link to the site.
  # 29: a mention or a label address that carries a query string (`?ref=confluence`)
  #     is the same person and the same catalogue, not a link to the site.
  # 30: a widget connector is the page it names — a frame when the deployment
  #     allows that host, and always the address under it.
  # 31: a widget connector's address is read from the reference it is stored as,
  #     so a body mirrored under 30 (where the address read as empty) is re-read
  #     instead of keeping "the macro names no address".
  # 32: a roadmap planner is drawn from the plan the editor stores in it — its
  #     lanes, bars and markers on the plan's own timeline — instead of staying
  #     the widget for a macro Confluence will not expand for a reader.
  # 33: a content tree reads the root the editor writes (`@home`, the space key
  #     beside it), so a tree a person inserted is drawn instead of answering
  #     "the root is not in the mirror".
  # 34: a two-column layout is macro chrome like a panel's — earned by a declared
  #     `section`, so a `sectionColumnWrapper` pasted into the storage as prose
  #     no longer draws columns the site never showed.
  # 35: a live search box is the way to the mirror's own search — narrowed to the
  #     page's space, and with the link that searches everything — instead of
  #     staying the widget for a macro Confluence will not expand for a reader.
  # 36: a roadmap bar that names a page is a link to that page here, through the
  #     audience rule, instead of a bar with no way to follow it.
  # 37: a widget connector's declared height is the frame's height, so a player
  #     is drawn in the band its vendor built it for.
  # 38: a link the site writes for a person's own space (`/display/~account`), a
  #     space's overview, or the activity screen is a link inside the mirror,
  #     instead of a trip off it to a site the reader may have no account on.
  # 39: a page a stranger may read is drawn from the body the site serves a
  #     stranger (`anonymous_export_view`), so the one stored body carries no
  #     names or faces it does not have to.
  # 40: a widget connector's template names the vendor, so a YouTube address is
  #     framed at the address its player is served from (`/embed/…`) instead of
  #     at the page address the site refuses to frame.
  # 41: the frame the site itself renders for a widget connector is kept where an
  #     operator allowed the host — read the way a browser reads it (`//host` is
  #     https) — instead of being replaced by "this content cannot be shown",
  #     which is what a mirrored page showed for every embed.
  # 42: the `spaces` macro's own directory (`browsespace.action`) is the mirror's
  #     `/spaces` screen instead of a trip off it.
  # 43: a profile picture links to a person's page here only when the mirror holds
  #     that person; the people route answers 404 for anybody else.
  # 44: a page's own properties are drawn as the table its `pageproperties` macro
  #     declares, instead of staying the widget for a macro the export view does
  #     not expand.
  # 45: a slide deck names the deck it embeds instead of staying the widget for a
  #     macro the export view does not expand.
  # 46: a database is drawn as a still of its table — columns in the database's
  #     order and the first rows — instead of only being named and linked.
  # 47: a page that embeds a database, a board or a deck is re-read on the
  #     live-doc floor, because the embedded content moves without the page's
  #     own version.
  # 48: a database's select cells are their labels and its user cells are people's
  #     names here, instead of blank cells.
  # 49: a still's labels and people are links into the mirror's taxonomies, and a
  #     deck is drawn as its card — name and version — instead of a sentence.
  # 50: a still wider than the reading column scrolls beside it, instead of
  #     breaking its own column headings over two lines.
  # 51: a still's caption carries the database's own name, because "Database in
  #     Confluence" does not say which one the fields belong to.
  # 52: a deck is kept as a page of the mirror and the still's title links there,
  #     instead of sending a reader to a product they may have no licence for.
  # 53: a file a Data Center body names by its page's title
  #     (`/download/attachments/embedded-page/…`) is the mirror's own file, so a
  #     DC mirror's pictures are served here instead of from the site.
  # 54: a player this mirror knows (`Sync.Embeds.Vendors`) is framed without an
  #     administrator naming its host — the site writes exactly that frame when a
  #     page author pastes a YouTube link — and a frame that is still refused
  #     says which reason it is, instead of "rendered live by Confluence" for
  #     all of them.
  def revision, do: 54

  @type context :: %{
          optional(:page) => ConfluencePhxMirror.Mirror.Page.t(),
          required(:space_key) => String.t(),
          required(:base_url) => String.t() | nil,
          optional(:storage) => String.t() | nil,
          optional(:pages) => %{integer() => page_ref()},
          optional(:attachments) => %{{integer(), String.t()} => attachment_ref()},
          optional(:attachment_lookup) => (integer(), String.t() -> attachment_ref() | nil),
          optional(:attachment_title_lookup) => (String.t(), String.t(), String.t() ->
                                                   attachment_ref() | nil),
          optional(:space_lookup) => (String.t() -> ConfluencePhxMirror.Mirror.Space.t() | nil),
          optional(:person_lookup) => (String.t() -> term()),
          optional(:title_lookup) => (String.t(), String.t() ->
                                        {:ok, ConfluencePhxMirror.Mirror.Page.t()}
                                        | {:error, term()}
                                        | %{
                                            space_key: String.t(),
                                            confluence_id: integer(),
                                            slug: String.t()
                                          }
                                        | nil)
        }

  @type link :: %{
          href: String.t(),
          kind: String.t(),
          target_confluence_id: integer() | nil,
          label: String.t() | nil
        }

  @type result :: %{html: String.t(), links: [link()], text: String.t()}

  # iframe/object/embed are not stripped here: they are replaced by an honest
  # placeholder in `replace_live_only_content/2`, which runs later — except a
  # frame this deployment allowed, which that step keeps.
  @unsafe_elements ~w(script applet form input button)
  @url_attributes ~w(href src action formaction poster)

  # Macros Confluence renders in the browser (Jira issues, page tree, Connect
  # and Forge apps) do not survive the REST API: the export carries an iframe or
  # an unexpanded macro. A static mirror cannot run them, so it says so instead
  # of pretending — inventing output would be a lie about the source. The keys
  # are Confluence's own `ac:name` values; the ones the mirror can draw never
  # reach this map (`Sync.DynamicContent.Marker` intercepts them first).
  @live_only_elements ~w(iframe object embed)

  # The keys are the `ac:name` values a page actually stores, which is not always
  # the name Confluence's own documentation gives the macro: the tasks report is
  # `tasks-report` in storage, and a map that knew only `tasks-report-macro` made
  # the widget say "The tasks-report macro" instead of naming the thing.
  @macro_labels %{
    "jira" => "a Jira issues search",
    "jiraissues" => "a Jira issues list",
    "jirachart" => "a Jira chart",
    "advanced-roadmaps-plan-macro" => "an Advanced Roadmaps plan",
    "space-attachments" => "a space attachments list",
    "spaces-list" => "a spaces list",
    "gadget" => "an external gadget",
    "iframe" => "an embedded page",
    "rss" => "an RSS feed",
    "roadmap" => "a roadmap",
    "chart" => "a chart",
    "gallery" => "an image gallery"
  }

  # A macro whose body *is* its answer: the excerpt a page declares for others to
  # include. There is nothing to draw and nothing to explain, so the words stay —
  # wrapped the way Confluence's own export view wraps them, so that an excerpt
  # include on another page finds the region whether or not the export expanded
  # this macro for us.
  @body_is_the_answer ~w(excerpt)

  # Floki's parser drops text runs that are only whitespace, but the exporter
  # relies on them for the visible space between inline elements (two status
  # lozenges would touch, `<strong>` next to `<em>` would read "onetwo").
  # Each run travels through the parse as a marker and comes back verbatim.
  @inter_tag_space ~r/(?<=>)\s+(?=<)/u
  @space_marker ~r/\x{E000}([A-Za-z0-9_-]+)\x{E001}/u

  @doc """
  Sanitises and rewrites `html` for `context`.

  Returns the rewritten HTML, the links found in it and its plain text.
  """
  @spec render(String.t() | nil, context()) :: result()
  def render(nil, _context), do: %{html: "", links: [], text: ""}
  def render("", _context), do: %{html: "", links: [], text: ""}

  def render(html, context) when is_binary(html) do
    nodes =
      html
      |> mark_spaces()
      |> Floki.parse_fragment!()
      |> remove_unsafe_elements()
      |> drop_undeclared_macro_chrome(context)
      |> Adf.repair(context)
      |> expand_raw_html(context)

    # Links are collected *before* rewriting, while hrefs still carry the
    # Confluence identity the link table needs.
    links =
      nodes
      |> Floki.find("a[href]")
      |> Enum.map(&link_record(&1, context))
      |> Enum.uniq()

    drawn =
      nodes
      |> traverse_and_rewrite(context)
      |> code_gutters()
      |> replace_live_only_content(context)

    rewritten =
      drawn
      |> Floki.raw_html()
      |> Emoticons.characters()
      |> restore_spaces()

    # The text comes from the tree that was just drawn, not from parsing the
    # HTML above again: a page of 230 kB spent a third of its render on the
    # second parse (docs/performance.md). `text_of/1` is the same three steps
    # `plain_text/1` takes, applied to nodes.
    %{html: rewritten, links: links, text: text_of(drawn)}
  end

  @doc "Plain text of rendered HTML, used for Postgres full-text search."
  def plain_text(html) when is_binary(html) do
    html
    |> Floki.parse_fragment!()
    |> plain_text_of_nodes()
  end

  def plain_text(_), do: ""

  defp text_of(nodes), do: plain_text_of_nodes(nodes)

  defp plain_text_of_nodes(nodes) do
    nodes
    |> drop_text_excluded()
    |> Floki.text(sep: " ")
    |> Emoticons.characters()
    |> restore_spaces()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  # Confluence's `export_view` inlines its own colour rules in `<style>` blocks.
  # Those rules are kept in the rendered HTML (they style the page), but their
  # text content is not prose: leaving it in `body_text` puts
  # `[data-colorid=…]{color:#97a0af}` into previews and search snippets.
  @text_excluded_elements ~w(style script noscript head title template)

  defp drop_text_excluded(nodes) do
    drop_elements(nodes, @text_excluded_elements)
  end

  defp remove_unsafe_elements(nodes) do
    drop_elements(nodes, @unsafe_elements)
  end

  # One walk for the whole list of names. `Floki.filter_out/2` takes one selector
  # and walks the tree, so dropping six element names walked the page six times —
  # and a large body is tens of thousands of nodes before anything is drawn
  # (docs/performance.md).
  defp drop_elements(nodes, names) do
    drop = MapSet.new(names)

    nodes
    |> Enum.map(&drop_element(&1, drop))
    |> Enum.reject(&is_nil/1)
  end

  defp drop_element({tag, attrs, children}, drop) when is_binary(tag) do
    if MapSet.member?(drop, tag), do: nil, else: {tag, attrs, drop_children(children, drop)}
  end

  defp drop_element(text, _drop), do: text

  defp drop_children(children, drop) do
    children
    |> Enum.map(&drop_element(&1, drop))
    |> Enum.reject(&is_nil/1)
  end

  # Confluence's HTML macro *is* its body: the author hands the renderer markup
  # and the site draws it. Two things make that awkward.
  #
  # The export view does not carry the macro at all — it leaves a picture of one —
  # so the markup is read from the storage, where the page declares it, and matched
  # to the picture in reading order, the way a panel's icon already is. And the
  # markup is the author's, not the mirror's, so it goes through the same sanitiser
  # as the rest of the page: spliced here, before the attribute pass, because by
  # the time a macro is drawn that pass has already run.
  @raw_html_macros ~w(html)

  # Confluence Cloud writes `<ac:structured-macro>`; a Data Center install writes
  # `<ac:macro>` for the very same declaration (its storage kept the short name
  # when the editor moved on). Read as one thing here, or a DC body's macros have
  # no parameters and never become markers.
  @macro_tags ~w(ac:structured-macro ac:macro)

  defp expand_raw_html(nodes, context) do
    {expanded, _unused} = splice_raw_html(nodes, raw_html_bodies(context))
    expanded
  end

  # One body per declaration, in reading order.
  defp raw_html_bodies(%{storage: storage}) when is_binary(storage) do
    storage
    |> Floki.parse_fragment!()
    |> elements()
    |> Enum.filter(&raw_html?/1)
    |> Enum.map(fn {_tag, _attrs, children} -> plain_text_body(children) end)
  end

  defp raw_html_bodies(_context), do: []

  defp splice_raw_html(nodes, bodies), do: Enum.flat_map_reduce(nodes, bodies, &splice_node/2)

  defp splice_node({tag, attrs, children}, bodies) when tag in @macro_tags do
    if raw_html_macro?(attribute(attrs, "ac:name")) do
      drawn_body(bodies, children)
    else
      {children, rest} = splice_raw_html(children, bodies)
      {[{tag, attrs, children}], rest}
    end
  end

  defp splice_node({"img", attrs, _children} = node, bodies) do
    if raw_html_macro?(placeholder_macro(attrs)),
      do: drawn_body(bodies, []),
      else: {[node], bodies}
  end

  defp splice_node({tag, attrs, children}, bodies) do
    {children, rest} = splice_raw_html(children, bodies)
    {[{tag, attrs, children}], rest}
  end

  defp splice_node(other, bodies), do: {[other], bodies}

  # The declared body first; an element that carries its own is the fallback, for
  # a source whose export view did expand the macro after all.
  defp drawn_body([body | rest], _children), do: {drawn(body), rest}
  defp drawn_body([], children), do: {drawn(plain_text_body(children)), []}

  defp drawn(body) do
    body |> Floki.parse_fragment!() |> remove_unsafe_elements()
  end

  defp plain_text_body(children) do
    children
    |> Enum.flat_map(fn
      {"ac:plain-text-body", _attrs, text} -> [Floki.text(text)]
      _other -> []
    end)
    |> Enum.join()
  end

  defp raw_html?({tag, attrs, _children}) when tag in @macro_tags,
    do: raw_html_macro?(attribute(attrs, "ac:name"))

  defp raw_html?(_element), do: false

  defp raw_html_macro?(name) when is_binary(name),
    do: String.downcase(String.trim(name)) in @raw_html_macros

  defp raw_html_macro?(_name), do: false

  # What a family of macro chrome is allowed to draw. `export_view` is HTML, and
  # HTML cannot tell a macro from a paragraph pasted to look like one: Confluence
  # keeps such markup in the page's storage, refuses to *render* it — its page
  # comes from the editor's document, where that markup is prose — and a mirror
  # that trusts the HTML draws a panel the site never showed.
  #
  # The storage is where a macro is declared (`ac:structured-macro ac:name=…`),
  # so each family may draw as many blocks as the storage declares macros that
  # produce it, in reading order. Past that, the wrapper goes and the words
  # inside it stay, which is exactly what Confluence shows.
  # Not listed: `excerpt-macro`. An excerpt is not decoration — another page
  # includes it, and the marker is how `DynamicContent.Include` finds the words
  # to include, so removing it would break a page that consumes this one.
  @chrome_families [
    {"confluence-information-macro", ["tip", "note", "info", "warning"]},
    {"code", ["code", "noformat"]},
    {"panel", ["panel"]},
    {"aui-lozenge", ["status"]},
    {"status-macro", ["status"]},
    {"expand-container", ["expand"]},
    {"toc-macro", ["toc"]},
    # A two-column layout is structure rather than decoration — the export keeps
    # the wrapper, the row and each column's own width — but it is the same
    # bargain: a section the storage declares draws, and a `sectionColumnWrapper`
    # pasted in as prose does not.
    {"sectionColumnWrapper", ["section"]}
  ]

  # The modern editor does not always write a structured macro: a panel, a
  # status or a code block inserted from its palette is stored as an ADF node
  # (Confluence keeps the editor's document inline), and those are macros all
  # the same. Counted here by the name the export gives their chrome.
  @adf_names %{
    "panel" => "panel",
    "status" => "status",
    "codeBlock" => "code",
    "expand" => "expand",
    "expandable" => "expand"
  }
  # The inside of a chrome block: these carry no meaning of their own and only
  # appear within a family, so they go when their wrapper goes. The layout's
  # chain is listed whole — a wrapper left out of it would rescue every column
  # beneath it from the stripping the section above it earned.
  @chrome_parts ~w(panelContent panelHeader codeContent codeHeader pdl
                   confluence-information-macro-body confluence-information-macro-icon
                   expand-content expand-control expand-control-icon expand-control-text
                   sectionMacro sectionMacroWithBorder sectionMacroRow columnMacro) ++ []

  defp drop_undeclared_macro_chrome(nodes, context) do
    case declared_macros(context) do
      # A body from a source that carries no storage cannot be judged this way,
      # so it keeps every block it has rather than losing what may be earned.
      nil ->
        nodes

      names ->
        # The panels carry icons the export view drops, and the queue is what
        # says which panel showed which glyph: declarations and drawn panels are
        # matched by order alone. A panel with no icon still holds its place.
        budget = {chrome_budget(names), panel_icons(context)}
        {budgeted, _left} = budget_chrome(nodes, budget)
        budgeted
    end
  end

  defp declared_macros(%{storage: storage}) when is_binary(storage) do
    storage
    |> Floki.parse_fragment!()
    |> elements()
    |> Enum.flat_map(&declared_name/1)
  end

  defp declared_macros(_context), do: nil

  defp declared_name({tag, attrs, _children}) when tag in @macro_tags do
    case attribute(attrs, "ac:name") do
      name when is_binary(name) -> [name |> String.trim() |> String.downcase()]
      _no_name -> []
    end
  end

  defp declared_name({"ac:adf-node", attrs, _children}) do
    case attribute(attrs, "type") do
      type when is_binary(type) -> List.wrap(Map.get(@adf_names, type))
      _no_type -> []
    end
  end

  defp declared_name(_element), do: []

  defp chrome_budget(names) do
    Map.new(@chrome_families, fn {token, earned_by} ->
      {token, Enum.count(names, &(&1 in earned_by))}
    end)
  end

  # One entry per panel the storage declares, in reading order: the emoji a
  # classic panel names, or nil — a panel without one still takes its turn in
  # the queue, because the export view's panels and the storage's declarations
  # are matched by order alone. A typed panel's tone is `Sync.Adf.Panel`'s half.
  defp panel_icons(context) do
    context
    |> declared_panels()
    |> Enum.map(&panel_icon/1)
  end

  # A classic panel names its emoji twice: `panelIcon` is the shortcode,
  # `panelIconId` the Atlassian id or a Twemoji code point.
  defp panel_icon({_tag, _attrs, children}) do
    parameters = panel_parameters(children)

    Emoticons.glyph(parameters["panelIconId"]) ||
      Emoticons.glyph(parameters["panelIcon"])
  end

  defp declared_panels(%{storage: storage}) when is_binary(storage) do
    storage
    |> Floki.parse_fragment!()
    |> elements()
    |> Enum.filter(&declared_panel?/1)
  end

  defp declared_panels(_context), do: []

  defp declared_panel?({tag, attrs, _children}) when tag in @macro_tags do
    case attribute(attrs, "ac:name") do
      name when is_binary(name) -> String.downcase(String.trim(name)) == "panel"
      _no_name -> false
    end
  end

  # A panel the editor stored as an ADF node still takes its place in the queue,
  # so the two kinds of panel cannot shift each other's icons.
  defp declared_panel?({"ac:adf-node", attrs, _children}), do: attribute(attrs, "type") == "panel"

  defp declared_panel?(_element), do: false

  defp panel_parameters(children) do
    children
    |> Enum.filter(&match?({"ac:parameter", _, _}, &1))
    |> Map.new(fn {"ac:parameter", attrs, value} ->
      {attribute(attrs, "ac:name"), value |> Floki.text() |> String.trim()}
    end)
  end

  defp take_icon("panel", [icon | rest]), do: {icon, rest}
  defp take_icon(_token, icons), do: {nil, icons}

  # Reading order matters: a declared macro earns the first block of its family
  # in the document, and a paste that happens to come earlier keeps nothing.
  defp budget_chrome(nodes, budget), do: Enum.flat_map_reduce(nodes, budget, &budget_node/2)

  defp budget_node({tag, attrs, children}, {budget, icons} = state) do
    case chrome_token(attrs) do
      nil ->
        {children, state} = budget_chrome(children, state)
        {[{tag, attrs, children}], state}

      token ->
        case Map.get(budget, token, 0) do
          left when left > 0 ->
            {children, {budget, icons}} =
              budget_chrome(children, {Map.put(budget, token, left - 1), icons})

            {icon, icons} = take_icon(token, icons)
            {[{tag, with_glyph(attrs, icon), with_icon(children, icon)}], {budget, icons}}

          _undeclared ->
            # The wrapper goes and its words stay: what Confluence shows.
            unwrap_chrome(children, {budget, icons})
        end
    end
  end

  defp budget_node(other, state), do: {[other], state}

  # Confluence draws a panel's emoji at the start of its body, beside the words.
  defp with_icon(children, nil), do: children

  defp with_icon(children, glyph) do
    put_icon(children, {"span", [{"class", "mirror-panel-icon"}], [glyph]})
  end

  # A panel that declares a glyph draws *that* glyph, not the badge the mirror
  # draws for a typed panel: two icons on one card is not what the site shows.
  # The class is the renderer's word for "this panel has an icon of its own",
  # and the stylesheet drops the badge (and its room) because of it.
  defp with_glyph(attrs, nil), do: attrs

  defp with_glyph(attrs, _glyph) do
    Enum.map(attrs, fn
      {"class", value} -> {"class", value <> " mirror-panel-iconic"}
      other -> other
    end)
  end

  defp put_icon(children, node) do
    case Enum.split_while(children, &(not panel_content?(&1))) do
      {before, [content | after_content]} ->
        before ++ [prepend_child(content, node)] ++ after_content

      {_none, []} ->
        [node | children]
    end
  end

  defp panel_content?({_tag, attrs, _children}) do
    attrs
    |> attribute("class")
    |> to_string()
    |> String.split()
    |> Enum.member?("panelContent")
  end

  defp panel_content?(_node), do: false

  # The glyph belongs beside the first *words*, and the words are a block inside
  # the body: a sibling `<span>` before it would be the body's first child, so
  # the margin rule meant for the paragraph would miss the paragraph and the
  # panel would sit one line lower — and taller — than the one beside it.
  @blocks ~w(p div ul ol blockquote table h1 h2 h3 h4 h5 h6 pre)

  defp prepend_child({tag, attrs, [first | rest]}, node) do
    case first do
      {inner, _attrs, _children} when inner in @blocks ->
        {tag, attrs, [prepend_child(first, node) | rest]}

      _text_or_nothing ->
        {tag, attrs, [node, first | rest]}
    end
  end

  defp prepend_child({tag, attrs, children}, node), do: {tag, attrs, [node | children]}

  # Inside a block that is going away, so is every wrapper that belongs to it.
  defp unwrap_chrome(children, state) do
    Enum.flat_map_reduce(children, state, fn
      {tag, attrs, inner}, state ->
        if chrome_wrapper?(attrs),
          do: unwrap_chrome(inner, state),
          else: budget_node({tag, attrs, inner}, state)

      other, state ->
        {[other], state}
    end)
  end

  defp chrome_wrapper?(attrs) do
    classes = class_tokens(attrs)
    Enum.any?(@chrome_parts, &(&1 in classes))
  end

  defp chrome_token(attrs) do
    classes = class_tokens(attrs)

    Enum.find_value(@chrome_families, fn {token, _earned_by} ->
      if token in classes, do: token
    end)
  end

  defp class_tokens(attrs) do
    case List.keyfind(attrs, "class", 0) do
      {_name, value} when is_binary(value) -> String.split(value)
      _none -> []
    end
  end

  # Confluence's code macro takes a `gutter` setting — line numbers or not — and
  # the export view keeps it: `data-syntaxhighlighter-params="brush: sql; gutter: true; …"`.
  # So the mirror honours the author's choice instead of making one for them.
  #
  # The numbers are a second `pre` beside the code rather than markup inside it:
  # the tokens a highlighter paints cross line boundaries, and cutting them apart
  # at every newline would be a parser's job for a cosmetic win. Two columns share
  # one line height, and the code scrolls sideways without taking its numbers.
  defp code_gutters(nodes) do
    Floki.traverse_and_update(nodes, fn
      {"pre", attrs, children} = pre ->
        if numbers?(attrs), do: with_gutter(pre, children), else: pre

      other ->
        other
    end)
  end

  defp numbers?(attrs) do
    params = attribute(attrs, "data-syntaxhighlighter-params") || ""

    has_class?(attrs, "syntaxhighlighter-pre") and
      match?([_], Regex.run(~r/gutter:\s*true/i, params))
  end

  defp with_gutter(pre, children) do
    numbers =
      children
      |> Floki.text(sep: "")
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {_line, number} -> Integer.to_string(number) end)

    {"div", [{"class", "mirror-code"}],
     [{"pre", [{"class", "mirror-code-gutter"}, {"aria-hidden", "true"}], [numbers]}, pre]}
  end

  defp replace_live_only_content(nodes, context) do
    {replaced, _declarations} = replace_nodes(nodes, declarations_by_name(context), context)

    replaced
  end

  # A cursor, not a plain walk: when a macro the mirror *can* draw arrives as
  # nothing but a picture of itself, its parameters have to be read from the
  # storage — in document order, the nth picture matching the nth declaration.
  defp replace_nodes(nodes, declarations, context) when is_list(nodes) do
    Enum.flat_map_reduce(nodes, declarations, fn node, seen ->
      replace_node(node, seen, context)
    end)
  end

  # A frame is content only where this deployment allowed the host it loads (or
  # the host is a player the mirror knows), and no stranger may reach the body;
  # anything else is replaced with the notice below.
  defp replace_node({"iframe", attrs, _children}, declarations, context),
    do: frame_node(attrs, declarations, context)

  defp replace_node({tag, _attrs, _children}, declarations, context)
       when tag in @live_only_elements,
       do: {List.wrap(unavailable("this embedded content", context)), declarations}

  # Confluence's `unknown-macro` placeholder is a *picture of a macro*, drawn by
  # the site under the reader's own session. Copied into a mirror it is a broken
  # image where a macro used to be — and in a window with no session it is a
  # blank box.
  #
  # So the name in the picture is looked up, not taken at face value: a macro the
  # mirror draws becomes the marker the storage-format path would have built,
  # with the parameters the storage declares (the picture carries the name and
  # nothing else). Everything else becomes the widget the renderer uses for a
  # macro it cannot draw.
  defp replace_node({"img", _attrs, _children} = node, declarations, context),
    do: image_node(node, declarations, context)

  defp replace_node({tag, _attrs, _children} = node, declarations, context)
       when tag in @macro_tags,
       do: macro_node(node, declarations, context)

  # Any other element may still hold one of the above inside it.
  defp replace_node({tag, attrs, children}, declarations, context) do
    {children, declarations} = replace_nodes(children, declarations, context)

    {[{tag, attrs, children}], declarations}
  end

  defp replace_node(other, declarations, _context), do: {[other], declarations}

  defp frame_node(attrs, declarations, context) do
    case frame(attrs, context) do
      {:ok, frame} -> {[frame], declarations}
      {:refused, reason} -> {List.wrap(refused_frame(reason, context)), declarations}
    end
  end

  defp image_node({"img", attrs, _children} = node, declarations, context) do
    case placeholder_macro(attrs) do
      nil ->
        {[node], declarations}

      name ->
        {declaration, declarations} = declared(declarations, name)

        case Marker.build(name, declaration.parameters) do
          {:ok, marker} ->
            {[marker], declarations}

          :error ->
            {plugin_drawing(name, declaration.parameters, context) ||
               MacroPlaceholder.widget(name,
                 label: label(name),
                 url: external_url(context),
                 content: MacroPlaceholder.source(declaration.text)
               ), declarations}
        end
    end
  end

  defp macro_node({_tag, attrs, children} = node, declarations, context) do
    # Children first: a macro may wrap other macros (a tab holding a panel), and
    # the wrapping macro is drawn from children that are already mirror-ready —
    # which is what the bottom-up traversal this replaced gave it.
    {children, declarations} = replace_nodes(children, declarations, context)

    case List.keyfind(attrs, "ac:name", 0) do
      {"ac:name", name} when name in @body_is_the_answer ->
        {List.wrap(excerpt_region(children)), declarations}

      {"ac:name", name} ->
        {List.wrap(drawn_macro(name, children, context)), declarations}

      nil ->
        {[node], declarations}
    end
  end

  defp drawn_macro(name, children, context) do
    parameters = parameters(children)
    body = rich_text_body(children)

    case VendorMacros.draw(name, Map.new(parameters), body) do
      {:ok, drawn} -> drawn
      :error -> unresolved(name, parameters, body, plain_text_body(children), context)
    end
  end

  # Two questions, the same two `Renderers.WidgetConnector` asks before it writes a
  # frame: may this address be framed, and may a stranger read this body? The
  # *why* is kept because the notice a reader gets has to name the reason —
  # "rendered live by Confluence" is true of a script and false of a player the
  # mirror could frame the day somebody names its host.
  defp frame(attrs, context) do
    with address when is_binary(address) <- attribute(attrs, "src"),
         {:ok, src} <- Embeds.frame_source(address) do
      if Publishing.stranger_reachable?(Map.get(context, :space_key)) do
        {:refused, :public_body}
      else
        {:ok, Embeds.Frame.node(src, height: declared_height(attrs))}
      end
    else
      nil -> {:refused, :no_address}
      :error -> {:refused, :host_not_allowed}
    end
  end

  defp refused_frame(:host_not_allowed, context) do
    notice(
      "This embed is left out: the mirror loads a third-party page only from a host an " <>
        "administrator has allowed.",
      context
    )
  end

  # One copy of a body is served to everybody, so a frame where a stranger may
  # read it would load the third party for every reader — the host is not the
  # question here, the audience is.
  defp refused_frame(:public_body, context) do
    notice(
      "This embed is left out of a page anyone may read: the mirror loads no third-party " <>
        "content for a stranger.",
      context
    )
  end

  defp refused_frame(:no_address, context), do: unavailable("this embedded content", context)

  # The site writes the frame's size into a `style`; a macro records it as a
  # `height`. The width is the reading column's either way.
  defp declared_height(attrs),
    do: attribute(attrs, "height") || style_height(attribute(attrs, "style"))

  defp style_height(style) when is_binary(style) do
    case Regex.run(~r/(?:\A|;)\s*height\s*:\s*(\d{1,4}(?:px)?)/i, style) do
      [_all, height] -> height
      _none -> nil
    end
  end

  defp style_height(_style), do: nil

  # The parameters each macro name declares, in document order. The storage is
  # walked as the tree it is, not scanned: a macro may sit inside another, or
  # inside a wrapper between the two — a whiteboard in an excerpt's body is the
  # real case — and anything that looks for closing tags textually loses the
  # nesting and every declaration after it.
  defp declarations_by_name(%{storage: storage}) when is_binary(storage) do
    storage
    |> Floki.parse_fragment!()
    |> elements()
    |> Enum.flat_map(&declaration/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp declarations_by_name(_context), do: %{}

  defp declaration({tag, attrs, children}) when tag in @macro_tags do
    case attribute(attrs, "ac:name") do
      name when is_binary(name) ->
        [
          {String.downcase(name),
           %{parameters: parameters(children), text: plain_text_body(children)}}
        ]

      _no_name ->
        []
    end
  end

  defp declaration(_element), do: []

  # Every element of a parsed document, in document order: a parent before its
  # children. Nothing here depends on which tags wrap which — that is the point.
  defp elements(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &elements/1)
  defp elements({tag, attrs, children}), do: [{tag, attrs, children} | elements(children)]
  defp elements(_text), do: []

  defp attribute(attrs, name) do
    case List.keyfind(attrs, name, 0) do
      {_key, value} -> value
      nil -> nil
    end
  end

  defp declared(declarations, name) do
    key = String.downcase(name)

    case Map.get(declarations, key, []) do
      [declaration | rest] -> {declaration, Map.put(declarations, key, rest)}
      [] -> {%{parameters: [], text: ""}, declarations}
    end
  end

  defp macro_label(name), do: Map.get(@macro_labels, name, "the #{name} macro")

  # Which macro a Confluence placeholder image stood for, or nil for an ordinary
  # picture. The name is in the query (`…/placeholder/unknown-macro?name=…`), and
  # the class says the same thing when the URL has been rewritten.
  defp placeholder_macro(attrs) do
    src = attrs |> List.keyfind("src", 0) |> src_or_empty()

    if has_class?(attrs, "wysiwyg-unknown-macro") or
         String.contains?(src, "placeholder/unknown-macro") do
      placeholder_macro_name(src)
    end
  end

  defp src_or_empty({_key, value}), do: value
  defp src_or_empty(nil), do: ""

  defp placeholder_macro_name(src) do
    with [_all, query] <- String.split(src, "?", parts: 2),
         %{"name" => name} when name != "" <- URI.decode_query(query) do
      name
    else
      _no_name -> "unknown"
    end
  end

  # A macro the mirror cannot draw still has content. Most of these are
  # containers — a tab whose body holds the page somebody wrote — so the content
  # goes inside the box, with the note after it, rather than being replaced by
  # the note.
  defp unresolved(name, parameters, body, text, context) do
    # A macro the mirror cannot draw is exactly the one a deployment has written
    # a script for, so the script is asked before the placeholder that says so.
    # `DynamicContent` asks again where a marker is expanded, which is how a
    # script also wins over a macro the mirror *can* draw.
    with nil <- plugin_drawing(name, parameters, context) do
      case Marker.build(name, parameters) do
        {:ok, marker} ->
          marker

        :error ->
          MacroPlaceholder.widget(name,
            label: label(name),
            url: external_url(context),
            content: body ++ MacroPlaceholder.source(text)
          )
      end
    end
  end

  # What a deployment's scripts draw for this macro, as nodes, or `nil` when none
  # of them names it. Both places that would otherwise draw a notice call this —
  # an `export_view` body carries an unknown macro as a picture of one, and a
  # storage body carries it as the macro itself.
  defp plugin_drawing(name, parameters, context) do
    case Plugins.macro(name, Map.new(parameters), Plugins.page_facts(context[:page])) do
      html when is_binary(html) -> Floki.parse_fragment!(html)
      _no_plugin -> nil
    end
  end

  defp label(name), do: VendorMacros.label(name) || macro_label(name)

  defp external_url(%{page: %{external_url: url}}) when is_binary(url) and url != "", do: url
  defp external_url(_context), do: nil

  # The excerpt region, in the shape Confluence's export view uses for one.
  defp excerpt_region(children) do
    [{"div", [{"class", "excerpt-macro"}], rich_text_body(children)}]
  end

  defp rich_text_body(children) do
    Enum.flat_map(children, fn
      {"ac:rich-text-body", _attrs, inner} -> inner
      _other -> []
    end)
  end

  # The options a stored macro carries, in the order the page wrote them.
  defp parameters(children) do
    Enum.flat_map(children, &List.wrap(parameter(&1)))
  end

  # A parameter's value is not always text. Confluence writes a reference as a
  # typed element — `<ri:page ri:content-title="…"/>`, `<ri:user ri:account-id="…"/>`
  # — and `<ac:parameter ac:name="">` around one carries no name at all: the kind
  # of thing it names *is* the name ("page", "user"). Read for its text alone, such
  # a parameter is empty, and the macro ends up naming nothing.
  defp parameter({"ac:parameter", attrs, value}) do
    case attribute(attrs, "ac:name") do
      name when is_binary(name) ->
        case reference(value) do
          {kind, named} -> {kind_name(name, kind), named}
          nil -> {name, value |> Floki.text() |> String.trim()}
        end

      _no_name ->
        nil
    end
  end

  defp parameter(_other), do: nil

  # Which attribute of a typed reference carries the identity, best first. A page
  # is named by its title before its id because that is the word `include` reads.
  @references %{
    "ri:page" => ["ri:content-title", "ri:content-id"],
    "ri:user" => ["ri:account-id", "ri:username", "ri:userkey"],
    "ri:attachment" => ["ri:filename"],
    "ri:space" => ["ri:space-key"],
    # A widget connector's address is a reference too, and its element carries no
    # text: read for text alone, the marker had no address and every widget from
    # the editor said it named none.
    "ri:url" => ["ri:value"]
  }

  defp reference(nodes) when is_list(nodes), do: Enum.find_value(nodes, &reference/1)

  # A reference is not always the parameter's *direct* child: a content tree
  # writes its root as `<ac:link><ri:page ri:content-title="@home"/></ac:link>`,
  # so a reader that only looked one level down found an empty parameter and the
  # tree arrived naming no root at all. Anything else is looked inside, and the
  # first typed reference found is the one the parameter means.
  defp reference({tag, attrs, children}) do
    with keys when is_list(keys) <- Map.get(@references, tag),
         value when is_binary(value) <- Enum.find_value(keys, &attribute(attrs, &1)) do
      {tag, value}
    else
      _itself_not_a_reference -> reference(children)
    end
  end

  defp reference(_node), do: nil

  defp kind_name("", kind), do: kind_word(kind)
  defp kind_name(name, _kind), do: name

  defp kind_word("ri:page"), do: "page"
  defp kind_word("ri:user"), do: "user"
  defp kind_word("ri:attachment"), do: "attachment"
  defp kind_word("ri:space"), do: "space"
  defp kind_word("ri:url"), do: "url"
  defp kind_word(_other), do: ""

  # The link is written as a plain Confluence URL so the usual anchor rewriting
  # turns it into an absolute link back to the original page.
  defp unavailable(what, context) do
    notice("#{what |> String.capitalize()} is rendered live by Confluence.", context,
      headline: "Sorry, this content cannot be shown in the static mirror."
    )
  end

  # The notice a reader gets wherever the mirror draws nothing: what is missing,
  # why, and the way to the page that has it. One shape, so a reason the mirror
  # learned later cannot arrive looking like a different kind of message.
  defp notice(reason, context, opts \\ []) do
    headline = Keyword.get(opts, :headline, "This content is not shown in the mirror.")

    {"div", [{"class", "mirror-unavailable"}],
     [
       {"p", [], [{"strong", [], [headline]}, " ", reason]},
       {"p", [], ["Open the ", original_link(context), " to see it there."]}
     ]}
  end

  defp original_link(%{page: %{external_url: url}}) when is_binary(url) and url != "" do
    {"a", [{"href", url}], ["original page"]}
  end

  defp original_link(_context), do: "original Confluence page"

  defp mark_spaces(html) do
    Regex.replace(@inter_tag_space, html, fn run ->
      "\uE000" <> Base.url_encode64(run, padding: false) <> "\uE001"
    end)
  end

  defp restore_spaces(html) do
    Regex.replace(@space_marker, html, fn _, encoded ->
      Base.url_decode64!(encoded, padding: false)
    end)
  end

  defp traverse_and_rewrite(nodes, context) do
    Floki.traverse_and_update(nodes, fn
      {"a", attrs, children} ->
        {"a", rewrite_anchor(attrs, children, context), children}

      {"img", attrs, children} ->
        case Emoticons.from_image(attrs) do
          nil -> {"img", rewrite_image(attrs, context), children}
          glyph -> glyph
        end

      {"div", attrs, children} ->
        if has_class?(attrs, "expand-container") do
          expand_to_details(children)
        else
          {"div", sanitise_attributes(attrs), children}
        end

      {tag, attrs, children} ->
        {tag, sanitise_attributes(attrs), children}

      other ->
        other
    end)
  end

  # Confluence's expand macro is a div pair toggled by JavaScript. A mirror has
  # no editing JavaScript, so it becomes the native, accessible equivalent: a
  # closed <details> with the original control text as <summary>.
  defp expand_to_details(children) do
    control = find_child(children, "expand-control")
    content = find_child(children, "expand-content")

    if control && content do
      {"details", [{"class", "expand-container"}],
       [
         {"summary", [{"class", "expand-control"}], reject_icon(control)},
         {"div", [{"class", "expand-content"}], content}
       ]}
    else
      {"div", [{"class", "expand-container"}], children}
    end
  end

  defp find_child(children, class) do
    Enum.find_value(children, fn
      {"div", attrs, kids} -> if has_class?(attrs, class), do: kids
      _ -> nil
    end)
  end

  defp reject_icon(children) do
    Enum.reject(children, fn
      {"span", attrs, _kids} -> has_class?(attrs, "expand-control-icon")
      _ -> false
    end)
  end

  defp has_class?(attrs, class) do
    case List.keyfind(attrs, "class", 0) do
      {"class", value} -> class in String.split(value)
      nil -> false
    end
  end

  defp rewrite_anchor(attrs, children, context) do
    case Floki.attribute({"a", attrs, children}, "href") do
      [href | _] ->
        case classify_href(href, context) do
          {:internal, path} -> attrs |> put_attribute("href", path) |> put_rel(context)
          {:attachment, path} -> put_attribute(attrs, "href", path)
          {:external, url} -> attrs |> put_attribute("href", url) |> put_rel(context)
        end

      [] ->
        attrs
    end
  end

  defp rewrite_image(attrs, context) do
    attrs =
      case Floki.attribute({"img", attrs, []}, "src") do
        [src | _] ->
          case classify_href(src, context) do
            {:attachment, path} -> put_attribute(attrs, "src", path)
            {:internal, path} -> put_attribute(attrs, "src", path)
            {:external, url} -> put_attribute(attrs, "src", url)
          end

        [] ->
          attrs
      end

    # A page can carry a dozen screenshots; lazy keeps the first paint cheap and
    # async keeps decoding off the main thread.
    attrs
    |> put_default("alt", "")
    |> put_default("loading", "lazy")
    |> put_default("decoding", "async")
    |> sanitise_attributes()
  end

  defp put_rel(attrs, context) do
    case List.keyfind(attrs, "href", 0) do
      {"href", href} ->
        if absolute_url?(href) and not same_origin?(href, context.base_url) do
          attrs
          |> put_default("rel", "noopener noreferrer")
          |> put_default("target", "_blank")
        else
          attrs
        end

      nil ->
        attrs
    end
  end

  defp put_default(attrs, name, value) do
    if List.keymember?(attrs, name, 0), do: attrs, else: [{name, value} | attrs]
  end

  defp put_attribute(attrs, name, value) do
    [{name, value} | List.keydelete(attrs, name, 0)]
  end

  @doc """
  Rewrites the links of an already rendered body that it can now answer.

  A page may be rendered before what it names exists in the mirror: a file whose
  owner arrives later in the same run, a page another space holds, a page that is
  simply not read yet. The first pass leaves each of those pointing at the
  source — a working link, not a broken one — and this is the second chance, run
  at the end of a sync. Only `href` and `src` on anchors and images are touched,
  and only when the answer is now a mirrored target, so everything else about
  the body stays exactly as it was and a link that was already right is not
  rewritten into something else.
  """
  @spec relink_links(String.t(), map()) :: String.t()
  def relink_links(html, context) when is_binary(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.traverse_and_update(fn
      {"a", attrs, children} -> {"a", relink(attrs, "href", context), children}
      {"img", attrs, children} -> {"img", relink(attrs, "src", context), children}
      node -> node
    end)
    |> Floki.raw_html()
    |> restore_spaces()
  end

  defp relink(attrs, attribute, context) do
    case List.keyfind(attrs, attribute, 0) do
      {_, value} ->
        case classify_href(value, context) do
          {:attachment, path} -> put_attribute(attrs, attribute, path)
          {:internal, path} -> put_attribute(attrs, attribute, path)
          _still_external -> attrs
        end

      nil ->
        attrs
    end
  end

  @doc false
  # Classifies a raw href into what the mirror should do with it:
  #
  # * `{:internal, path}`   – mirrored page or in-page anchor
  # * `{:attachment, path}` – mirrored attachment, rewritten to the blob route
  # * `{:external, url}`    – absolute URL back to the original / the web
  def classify_href(href, context) do
    href = String.trim(href || "")

    cond do
      href == "" -> {:external, href}
      String.starts_with?(href, "#") -> {:internal, href}
      unsafe_scheme?(href) -> {:external, "#"}
      true -> classify_address(href, context)
    end
  end

  # An address that could be one of the site's: a page, a screen the mirror
  # draws, a titled link, a person, an avatar, a file — or something to leave on
  # the site, made absolute so it still opens from here.
  defp classify_address(href, context) do
    cond do
      page_id = same_site_page_id(href, context) -> page_link(page_id, fragment(href), context)
      screen = site_screen(href, context) -> screen
      title = titled_page(href) -> titled_link(title, href, context)
      account_id = person_account(href) -> person_link(account_id, href, context)
      account_id = avatar_account(href) -> {:attachment, people_avatar_path(account_id)}
      attachment = attachment_from_path(href) -> attachment_link(attachment, href, context)
      true -> {:external, absolutise(href, context)}
    end
  end

  # The site's own spellings of screens the mirror draws itself: the activity
  # feed, the space directory, a person's space, a space and its overview, a
  # label's catalogue. Each answers nil when the path is none of those, which
  # leaves the href to the clauses below.
  defp site_screen(href, context) do
    cond do
      activity_screen?(href) -> {:internal, URLs.recent_path()}
      directory_screen?(href) -> {:internal, URLs.spaces_path()}
      account_id = personal_space_account(href) -> person_link(account_id, href, context)
      space_key = space_key_from_path(href) -> space_link(space_key, href, context)
      label = label_name_from_path(href) -> {:internal, URLs.label_path(label)}
      true -> nil
    end
  end

  # A mention is the site's people page for one account, and the mirror has a page
  # per author — so the name stays a link here, where a reader of a closed
  # deployment has an account. Only when the mirror holds a page for that person:
  # an author it has never seen keeps the site's link, as a page nobody mirrored
  # does.
  defp person_account(href) do
    case Regex.run(~r{/(?:wiki/)?people/([^/?#]+)(?:[?#].*)?$}, href) do
      [_, account_id] -> URI.decode(account_id)
      nil -> nil
    end
  end

  defp person_link(account_id, href, context) do
    if person_here?(account_id, context),
      do: {:internal, URLs.person_path(account_id)},
      else: {:external, absolutise(href, context)}
  end

  # The recently-updated macro names the site's activity screen with this path,
  # and the mirror answers that question itself.
  defp activity_screen?(href),
    do: String.contains?(href, "/plugins/recently-updated/changes.action")

  # The `spaces` macro's own directory is the `/spaces` screen here. It is asked
  # before the space key, because `browsespace.action` is spelled like a key.
  defp directory_screen?(href), do: String.contains?(href, "/spaces/browsespace.action")

  # A personal space is spelled `/display/~<account-id>` — a person's page
  # written as a space — and the macros that list people write it as the
  # author's link. It is the same link as a mention, so it goes to the person's
  # page here. A deeper path (`/display/~id/Page+Title`) is a page *inside* that
  # space, which is not a person's page and is left to the site.
  defp personal_space_account(href) do
    case Regex.run(~r{/(?:wiki/)?display/~([^/?#]+)(?:[?#].*)?$}, href) do
      [_, account_id] -> URI.decode(account_id)
      nil -> nil
    end
  end

  # Whether this account has a page in the mirror — the whole question a mention
  # asks. A body can name forty people, so the answer has to be one the caller can
  # give per name without reading a table: whatever it returns, a non-nil answer
  # means "yes". `Mirror.person_page?/1` is that answer (`person_lookup`).
  defp person_here?(account_id, context) do
    case Map.get(context, :person_lookup) do
      lookup when is_function(lookup, 1) -> lookup.(account_id) != nil
      _ -> false
    end
  end

  # A label is a catalogue the mirror draws from its own pages, so the name is a
  # link here whatever the label holds: a label no mirrored page carries answers
  # with an empty catalogue, which is a true thing to say about this mirror.
  # Confluence writes a label scoped to a space as `/label/KEY/NAME`; the
  # catalogue is the label's either way, so the key is dropped.
  defp label_name_from_path(href) do
    case Regex.run(~r{/(?:wiki/)?labels?/(?:[\w~.-]+/)?([^/?#]+)(?:[?#].*)?$}, href) do
      [_, name] -> URI.decode(name)
      nil -> nil
    end
  end

  # A face is not a file the site serves: `/aa-avatar/<account-id>` answers 302,
  # to Gravatar or to Atlassian's initials service. Left in a page, the path sends
  # every reader to two third parties and shows nothing once the site is
  # unreachable. The bytes are kept in the blob store beside the attachments, and
  # this is the route that serves them back to the reader who may see the page.
  defp avatar_account(href) do
    case Regex.run(~r{/aa-avatar/([^/?#]+)}, href) do
      [_, account_id] -> account_id
      nil -> nil
    end
  end

  defp people_avatar_path(account_id) do
    "/people/" <> URI.encode_www_form(account_id) <> "/avatar"
  end

  # A body names a space at the site's own address — `/wiki/spaces/KEY` today,
  # `/wiki/display/KEY` before that. The mirror has that screen, so the name stays
  # a link inside it: left alone it sends a reader off the mirror to a site they
  # may have no account on. Only when the mirror holds the space, which is the
  # rule a page link follows too — a key nobody mirrored keeps its site link.
  defp space_key_from_path(href) do
    case Regex.run(~r{/(?:spaces|display)/([^/?#]+)(?:/overview)?/?$}, href) do
      [_, key] -> URI.decode(key)
      nil -> nil
    end
  end

  defp space_link(key, href, context) do
    case space_of(key, context) do
      %{key: space_key} -> {:internal, space_screen(space_key, href)}
      _ -> {:external, absolutise(href, context)}
    end
  end

  # A space's overview and its home are two screens here, as they are on the
  # site: `/spaces/KEY/overview` is the catalogue, `/spaces/KEY` is the space's
  # first page.
  defp space_screen(key, href) do
    if String.contains?(href, "/overview"),
      do: URLs.space_overview_path(key),
      else: URLs.space_path(key)
  end

  defp space_of(key, context) do
    case Map.get(context, :space_lookup) do
      lookup when is_function(lookup, 1) -> lookup.(key)
      _ -> nil
    end
  end

  defp page_link(confluence_id, fragment, context) do
    case page_of(confluence_id, context) do
      %{space_key: space_key, confluence_id: id, slug: slug} ->
        {:internal, with_fragment(URLs.page_path(space_key, id, slug), fragment)}

      nil ->
        {:external,
         absolutise("/pages/viewpage.action?pageId=#{confluence_id}", context)
         |> with_fragment(fragment)}
    end
  end

  # A render of a whole listing knows every page it is about, so the map is the
  # answer. A repair of one already-rendered body knows none of them: it asks the
  # mirror about the one id in the link.
  defp page_of(confluence_id, context) do
    case get_in(context, [:pages, confluence_id]) do
      nil -> lookup(context, :page_lookup, confluence_id)
      page -> page
    end
  end

  defp lookup(context, key, value) do
    case Map.get(context, key) do
      fun when is_function(fun, 1) -> fun.(value)
      _no_lookup -> nil
    end
  end

  # A link to a page can name a place inside it, and a table of contents is a page
  # full of exactly that. The fragment is kept verbatim because the ids it names
  # are the ones the export already put on its headings (`Title-Heading`);
  # dropping it turns every entry into a link back to the page the reader is
  # already reading, where nothing appears to happen when it is pressed.
  defp fragment(href) do
    case String.split(href, "#", parts: 2) do
      [_path, fragment] when fragment != "" -> fragment
      _no_fragment -> nil
    end
  end

  defp with_fragment(path, nil), do: path
  defp with_fragment(path, fragment), do: path <> "#" <> fragment

  # Confluence's download path names the content the file hangs off, and that is
  # not always the page: a screenshot pasted into a comment is
  # `/download/attachments/9306117/…`, naming the comment, and a page that links
  # a colleague's file names *that* page. The map is keyed by the owner and the
  # filename, so a page file and a comment file of the same name cannot be
  # mistaken for one another, and the mirror still serves both under the page
  # they belong to.
  defp attachment_link({owner_id, filename}, href, context) do
    resolve_attachment(find_attachment(owner_id, filename, context), filename, href, context)
  end

  # DC names the owner of a file by title rather than by id, so the middle of the
  # path says nothing about which page the file belongs to; the mirror is asked.
  defp attachment_link({:embedded_page, space_key, title, filename}, href, context) do
    resolve_attachment(
      attachment_on_page(space_key, title, filename, context),
      filename,
      href,
      context
    )
  end

  defp resolve_attachment(
         %{confluence_id: attachment_id, page_confluence_id: page_id, space_key: space_key},
         filename,
         _href,
         _context
       ) do
    {:attachment, URLs.attachment_path(space_key, page_id, attachment_id, filename)}
  end

  defp resolve_attachment(_missing, _filename, href, context),
    do: {:external, absolutise(href, context)}

  # The page's own files are already in the context. One it does not own is
  # asked of the mirror, because a download URL names the owner and a link to
  # another page's file is as internal as a link to another page — when the
  # mirror holds it, which the lookup answers.
  defp find_attachment(owner_id, filename, context) do
    get_in(context, [:attachments, {owner_id, filename}]) ||
      ask_mirror(owner_id, filename, context)
  end

  defp ask_mirror(owner_id, filename, context) do
    case Map.get(context, :attachment_lookup) do
      lookup when is_function(lookup, 2) -> lookup.(owner_id, filename)
      _ -> nil
    end
  end

  # A file named by its page's title is a file the page may not own: DC writes
  # `embedded-page` for every reference it renders, a file on another page's
  # body included. The mirror answers, and a title it does not hold leaves the
  # address to the site it came from.
  defp attachment_on_page(space_key, title, filename, context) do
    case Map.get(context, :attachment_title_lookup) do
      lookup when is_function(lookup, 3) -> lookup.(space_key, title, filename)
      _ -> nil
    end
  end

  @doc false
  # An absolute link takes its id from a path, and a path alone cannot say whose
  # page it is: `https://elsewhere.example/pages/123` is not this mirror's page
  # 123, and rewriting it by shape would send a reader to a page the link never
  # named. Only an id-addressed link needs the check — the site's other spellings
  # are resolved by what the mirror holds, never by shape alone.
  defp same_site_page_id(href, context) do
    if absolute_url?(href) and not same_origin?(href, context.base_url),
      do: nil,
      else: page_id_from_path(href)
  end

  # Every id-addressed spelling Confluence writes for a page or a blog post:
  #
  #   * `/spaces/KEY/pages/<id>/<Title>` and `/spaces/KEY/blog/<id>/2026/03/01/<Title>`
  #   * `/pages/viewpage.action?pageId=<id>` and `/pages/viewblogpost.action?pageId=<id>`
  #   * `/x/<id>` and `/wiki/x/<id>`, the short link "copy link" gives
  #
  # A blog post is a page here with `type: "blogpost"`, so both land on the same
  # route and the same lookup.
  def page_id_from_path(href) do
    patterns = [
      ~r{/pages/(\d+)(?:/|\?|$|#)},
      ~r{/blog/(\d+)(?:/|\?|$|#)},
      ~r{/x/(\d+)(?:/|\?|$|#)},
      ~r{[?&]pageId=(\d+)}
    ]

    Enum.find_value(patterns, fn pattern ->
      case Regex.run(pattern, href) do
        [_, id | _] -> String.to_integer(id)
        _ -> nil
      end
    end)
  end

  # `display/KEY/Title` is how Data Center writes a page it cannot name by id,
  # and `viewpage.action?spaceKey=KEY&title=Title` is how it asks for one by
  # name. Neither says which page it is: only the mirror can answer, by title,
  # and a title it does not hold keeps the site's link.
  defp titled_page(href), do: displayed_title(href) || asked_title(href)

  defp displayed_title(href) do
    case Regex.run(~r{/(?:wiki/)?display/([^/?#]+)/([^?#]+)}, href) do
      [_, space_key, title | _] ->
        {URI.decode(space_key), URI.decode(String.replace(title, "+", " "))}

      _no_title_in_path ->
        nil
    end
  end

  defp asked_title(href) do
    case Regex.run(~r{viewpage\.action\?(?:[^#]*&)?spaceKey=([^&]+)[^#]*&title=([^&#]+)}, href) do
      [_, space_key, title | _] ->
        {URI.decode(space_key), URI.decode(String.replace(title, "+", " "))}

      _not_a_title_form ->
        nil
    end
  end

  defp titled_link({space_key, title}, href, context) do
    case titled_page_of(space_key, title, context) do
      %{space_key: key, confluence_id: id, slug: slug} ->
        {:internal, URLs.page_path(key, id, slug)}

      _not_mirrored ->
        {:external, absolutise(href, context)}
    end
  end

  defp titled_page_of(space_key, title, context) do
    case Map.get(context, :title_lookup) do
      lookup when is_function(lookup, 2) -> ref_of(lookup.(space_key, title))
      _no_lookup -> nil
    end
  end

  # A lookup answers with the address itself — the ingest's lean ref, which does
  # not read the page's bodies — or, for a caller that has a page in hand, with
  # the page: the same three fields either way.
  defp ref_of(%{space_key: _space_key} = ref), do: ref

  defp ref_of({:ok, page}) when is_map(page) do
    %{space_key: page.space.key, confluence_id: page.confluence_id, slug: page.slug}
  end

  defp ref_of(_not_found), do: nil

  # DC renders a reference to a file as
  # `/download/attachments/embedded-page/<space key>/<page title>/<file>`: the
  # owner is named, not numbered, and the page it names may be another one.
  @embedded_page_href ~r{/download/(?:thumbnails|attachments)/embedded-page/([^/?#]+)/([^/?#]+)/([^?#]+)}

  @doc false
  def attachment_from_path(href) when is_binary(href) do
    case Regex.run(@embedded_page_href, href) do
      [_, space_key, title, filename | _] ->
        {:embedded_page, URI.decode(space_key), URI.decode(title), URI.decode(filename)}

      _by_id ->
        attachment_by_id_from_path(href)
    end
  end

  def attachment_from_path(_absent), do: nil

  defp attachment_by_id_from_path(href) do
    patterns = [
      ~r{/download/(?:thumbnails|attachments)/(\d+)/([^?#]+)},
      ~r{/download/attachments/(\d+)/([^?#]+)}
    ]

    Enum.find_value(patterns, fn pattern ->
      case Regex.run(pattern, href) do
        [_, page_id, filename | _] -> {String.to_integer(page_id), URI.decode(filename)}
        _ -> nil
      end
    end)
  end

  defp unsafe_scheme?(href) do
    downcased = href |> to_string() |> String.trim() |> String.downcase()

    String.starts_with?(downcased, "javascript:") or
      String.starts_with?(downcased, "vbscript:") or
      String.starts_with?(downcased, "data:text/html")
  end

  @doc false
  def absolutise(href, %{base_url: base_url}) do
    cond do
      href == "" -> href
      String.starts_with?(href, "#") -> href
      absolute_url?(href) -> href
      is_nil(base_url) -> href
      String.starts_with?(href, "/") -> base_url |> origin() |> Kernel.<>(href)
      true -> base_url |> String.trim_trailing("/") |> Kernel.<>("/") |> Kernel.<>(href)
    end
  end

  defp origin(base_url) do
    uri = URI.parse(base_url)
    %{uri | path: nil, query: nil, fragment: nil} |> URI.to_string() |> String.trim_trailing("/")
  end

  defp absolute_url?(href), do: Regex.match?(~r{^[a-zA-Z][a-zA-Z0-9+.-]*:}, href)

  defp same_origin?(href, base_url) do
    with %URI{host: host} when is_binary(host) <- URI.parse(href),
         %URI{host: base_host} when is_binary(base_host) <- URI.parse(base_url || "") do
      String.downcase(host) == String.downcase(base_host)
    else
      _ -> false
    end
  end

  defp link_record(anchor, context) do
    href = anchor |> Floki.attribute("href") |> List.first() || ""
    label = anchor |> Floki.text() |> String.trim() |> String.slice(0, 200)

    case classify_href(href, context) do
      {:internal, path} ->
        %{
          href: path,
          kind: "internal",
          target_confluence_id: page_id_from_path(href),
          label: label
        }

      {:attachment, path} ->
        %{href: path, kind: "attachment", target_confluence_id: nil, label: label}

      {:external, url} ->
        %{
          href: url,
          kind: "external",
          target_confluence_id: waiting_for(href, context),
          label: label
        }
    end
  end

  # What an unresolved link is waiting for, when the path says: a page by its id,
  # or the owner of a file by the id in its download path. Keeping the id is what
  # lets the mirror find this page again the moment that target is written,
  # instead of scanning bodies on a guess.
  defp waiting_for(href, context) do
    case same_site_page_id(href, context) do
      nil ->
        case attachment_from_path(href) do
          {owner_id, _filename} when is_integer(owner_id) -> owner_id
          _no_owner -> nil
        end

      page_id ->
        page_id
    end
  end

  defp sanitise_attributes(attrs) do
    attrs
    |> Enum.reject(fn {name, _value} -> String.starts_with?(String.downcase(name), "on") end)
    |> Enum.map(fn {name, value} -> {name, sanitise_attribute(name, value)} end)
  end

  defp sanitise_attribute(name, value) when name in @url_attributes do
    if unsafe_scheme?(value), do: "#", else: value
  end

  defp sanitise_attribute(_name, value), do: value
end
