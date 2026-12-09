defmodule ConfluencePhxMirror.Sync.DynamicContent.Renderers.WidgetConnector do
  @moduledoc """
  *Widget Connector*: somebody else's page, shown inside this one.

      <ac:structured-macro ac:name="widget">
        <ac:parameter ac:name="url">https://www.youtube.com/watch?v=abc</ac:parameter>
      </ac:structured-macro>

  Confluence resolves this in the reader's browser, so the export carries an
  unexpanded macro. What it holds is an address, and an address is enough to draw
  it: a frame, when this deployment allows the host, with the address printed
  under it in muted type and still a link.

  The macro also records the template Confluence would draw it with, and that is
  the part which knows *what the address is*. For a vendor whose player needs an
  address of its own — YouTube serves one from `/embed/` and refuses to be framed
  anywhere else — the frame gets that address and the page keeps the one the
  author pasted (`Sync.Embeds.Vendors`). A macro with no template, or with one
  nobody has seen, is framed as the address it holds: guessing how a vendor
  spells its player draws nothing at all.

  The address is always there, because the frame is the part that may be
  missing — a host nobody allowed (`Sync.Embeds`), a page in a space a stranger
  may read, which is stored without a frame because one copy of a body is served
  to every reader, an export opened offline, or a third party that is down. A
  reader who gets no frame gets the address rather than an empty box.

  The macro also records a `width` and a `height`, and only the height is
  obeyed. A player comes in its vendor's bands — 300px, 315px — and a frame
  drawn at the mirror's own 16:9 is a different picture, so a declared height is
  kept, within a readable range: below it the frame is a strip, and a page is not
  allowed to hand a reader a screenful it never drew. The width is the mirror's:
  the frame fills the reading column, where a fixed 600px frame is a narrow box
  on a wide screen and a sideways scroll on a phone. `Sync.Embeds.Frame` writes
  the node, so this macro's frame and the one the site itself rendered are the
  same block.
  """

  @behaviour ConfluencePhxMirror.Sync.DynamicContent.Renderer

  alias ConfluencePhxMirror.Publishing
  alias ConfluencePhxMirror.Sync.DynamicContent.{Context, Nodes}
  alias ConfluencePhxMirror.Sync.Embeds
  alias ConfluencePhxMirror.Sync.Embeds.{Frame, Vendors}

  @impl true
  def render(attrs, %Context{} = context) do
    case address(attrs) do
      nil -> [Nodes.notice("Widget connector: the macro names no address.")]
      address -> block(address, attrs, context)
    end
  end

  # A macro that names an address we will not follow says so; the words are
  # quoted, not linked, because a `javascript:` value is not a link.
  defp block(address, attrs, context) do
    case Embeds.linkable?(address) do
      :error ->
        [Nodes.notice("Widget connector: #{inspect(address)} is not a web address.")]

      {:ok, href} ->
        case frame(address, attrs, context) do
          {:ok, src} ->
            [Frame.node(src, height: Map.get(attrs, "height")), address_line([link(href)])]

          refusal ->
            [address_line([refused_embed(refusal), link(href)])]
        end
    end
  end

  # Why there is no frame, in the line that stays where one would have been.
  # Three reasons, and a reader told the wrong one cannot tell the operator what
  # to change: the space is one a stranger may read, the host is nobody's to
  # allow, or the vendor itself cannot play this address.
  defp refused_embed(:public_body),
    do: "Embedded content, left out of a page anyone may read: "

  defp refused_embed(:host_not_allowed),
    do: "Embedded content, not framed here — no administrator allowed its host: "

  defp refused_embed(:unplayable), do: "Embedded content: "

  # The frame is for an address this deployment allows *and* a space no stranger
  # can reach: a public deployment serves one stored body to everybody, so the
  # body a stranger opens must not load a third party for anyone. "Allows" is
  # `Embeds.frame_source/1`: an operator's host, or a player the mirror knows —
  # the site's own rendering of a pasted link is the second kind.
  defp frame(address, attrs, context) do
    if stranger_reachable?(context), do: :public_body, else: frame_for(address, attrs)
  end

  defp frame_for(address, attrs) do
    case frame_address(address, attrs) do
      {:ok, src} ->
        case Embeds.frame_source(src) do
          {:ok, allowed} -> {:ok, allowed}
          :error -> :host_not_allowed
        end

      :error ->
        :unplayable
    end
  end

  # The template is what knows what the address is, so a vendor it names decides
  # the address the frame needs; a macro without one is framed as it stands.
  defp frame_address(address, attrs) do
    case Vendors.name(Map.get(attrs, "template"), Map.get(attrs, "overlay")) do
      nil -> {:ok, address}
      vendor -> Vendors.frame_source(vendor, address)
    end
  end

  defp stranger_reachable?(%Context{space: space}), do: Publishing.stranger_reachable?(key(space))

  defp key(%{key: key}), do: key
  defp key(_space), do: nil

  defp address_line(children),
    do: {"p", [{"class", "mirror-embed-source mirror-embed-address"}], children}

  defp link(href) do
    {"a", [{"href", href}, {"rel", "noopener noreferrer nofollow"}], [href]}
  end

  # The macro's address is the parameter Confluence calls `url`; a marker built
  # from storage reaches us with the same word, and `data-url` is how the
  # expander spells it.
  defp address(attrs), do: blank_to_nil(Map.get(attrs, "url"))

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil
end
