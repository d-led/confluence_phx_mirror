defmodule ConfluencePhxMirrorWeb.ContentSecurityPolicy do
  @moduledoc """
  The one policy every HTML surface the application serves is written under.

  Scripts may only come from the mirror itself (LiveView is bundled into
  `assets/js/app.js`); styles stay inline-friendly because Confluence's HTML
  carries style attributes and the palette is emitted per request.

  `frame-src` is built from `Sync.Embeds`: the hosts an operator allowed a
  widget connector to embed, and nothing else. Built here rather than written
  down twice, so the renderer that writes a frame and the policy that permits
  it cannot drift apart — a host nobody named is not framed by the renderer,
  and a frame it did write is never blocked.

  `form-action` is the page's own origin by default. A page whose form answers
  with a redirect to another origin names that origin too — the browser checks
  `form-action` on the redirect as well as on the submission itself.
  """

  alias ConfluencePhxMirror.Sync.Embeds

  @doc """
  The policy as the `content-security-policy` header carries it.

  `form_action` lists the origins a form on the page may submit to, `'self'`
  first.
  """
  @spec policy([String.t()]) :: String.t()
  def policy(form_action \\ ["'self'"]) do
    "default-src 'self'; " <>
      "script-src 'self'; " <>
      "style-src 'self' 'unsafe-inline'; " <>
      "img-src 'self' data: https:; " <>
      "font-src 'self' data:; " <>
      "connect-src 'self' ws: wss:; " <>
      "object-src 'none'; " <>
      "base-uri 'self'; " <>
      "form-action #{Enum.join(form_action, " ")}; " <>
      "frame-src #{Enum.join(["'self'" | Embeds.frame_src()], " ")}; " <>
      "frame-ancestors 'none'"
  end
end
