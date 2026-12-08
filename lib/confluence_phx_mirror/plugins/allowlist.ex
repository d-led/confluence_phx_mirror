defmodule ConfluencePhxMirror.Plugins.Allowlist do
  @moduledoc """
  What a plugin script may call: Dune's default, plus the HTML tools it needs.

  A script that rewrites a page's HTML is not writing a regular expression over a
  string it cannot read — it wants to find a node, change an attribute and print
  the tree back. That is `Floki`, which the mirror already uses to turn the same
  HTML into Markdown, and leaving it out made the hook's own use case the one
  thing a script could not do.

  The addition is deliberately narrow:

    * `Floki` — parse, find, walk and print HTML or XML. Every function is pure:
      no file, no socket, no process, no clock.
    * `Phoenix.HTML` — escaping, for a script that puts a title or an attribute
      value inside markup it builds: `Phoenix.HTML.safe_to_string/1` turns a
      `html_escape/1` answer back into text a script can concatenate.

  Everything Dune's default refuses stays refused: `File`, `System`, `Process`,
  `Node`, `:erlang`'s side effects. A script gains the ability to *understand*
  markup, not the ability to reach outside the page it was given.
  """

  use Dune.Allowlist, extend: Dune.Allowlist.Default

  allow(Floki, :all)
  # Function names, not name/arity pairs: Dune's `only:` covers every arity of a
  # name it lists.
  allow(Phoenix.HTML, only: [:html_escape, :safe_to_string])
end
