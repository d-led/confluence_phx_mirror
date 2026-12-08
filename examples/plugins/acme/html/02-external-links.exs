# An outward link opens in a new tab; an internal one is left alone.
#
# The tree, not the text: `Floki` parses the page, so deciding whether a link is
# outward is a question about its `href` rather than about a regular expression
# that has to remember not to match `href` inside code samples.
html
|> Floki.parse_fragment!()
|> Floki.traverse_and_update(fn
  {"a", attrs, kids} ->
    case List.keyfind(attrs, "href", 0) do
      {"href", "http" <> _rest} -> {"a", [{"target", "_blank"} | attrs], kids}
      _internal_or_anchor -> {"a", attrs, kids}
    end

  other ->
    other
end)
|> Floki.raw_html()
