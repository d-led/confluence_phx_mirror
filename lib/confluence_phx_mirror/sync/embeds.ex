defmodule ConfluencePhxMirror.Sync.Embeds do
  @moduledoc """
  Which third-party pages the mirror may load inside one of its own.

  A *widget connector* says "show the page at this address", and the address is
  whatever somebody typed into Confluence: a stranger's site, a tracker, a
  `javascript:` URL. The mirror is a copy of other people's pages, so the answer
  is a list an operator writes down rather than a judgement a macro makes:

      CM_EMBED_HOSTS=youtube.com,player.vimeo.com

  Empty by default, which means nothing is embedded anywhere and a widget
  connector is the address itself. The list is an administrator's setting
  (`/admin/settings`, “Hosts a widget connector may embed”) and the variable is
  only what a deployment starts with, so naming a host needs no redeploy. Naming
  a host also covers its subdomains — `youtube.com` allows `www.youtube.com` —
  and the same list builds `frame-src` in the content security policy, so the
  renderer and the policy cannot disagree: a host nobody named is not framed,
  and a frame the renderer wrote is not blocked.

  **One address needs nobody's permission**: a player `Sync.Embeds.Vendors`
  knows, because it is not "whatever somebody typed" but the vendor's own
  documented player address, derived and checked by that module. The site writes
  exactly such a frame into `export_view` when a page author pastes a YouTube
  link, and refusing it left a notice where the original showed a video. A
  *public* body is the exception, as below — the question there is not the host
  but the reader. `frame_source/1` is what the renderer asks; `embeddable?/1` is
  the operator's list alone.

  A body is drawn once, at sync time, so a host named *after* a page was
  mirrored reaches that page at its next sync — the address a reader sees until
  then is the honest one for the body that was stored.

  Two questions this does not answer, because they belong elsewhere:
  `Publishing.stranger_reachable?/1` decides whether a reader who never signed
  in may be shown a third party at all (one copy of a body is served to
  everybody, so it is decided at sync time and per space), and `linkable?/1`
  is the narrower question of whether an address may be followed by a reader.

  A third one belongs to the vendor: some players are served only from an address
  of their own, which is what the macro's template names. `Sync.Embeds.Vendors`
  turns a known vendor's page address into the one a frame needs, and the list
  here is checked against *that* address — so the host the frame loads is the host
  an operator has to name.
  """

  alias ConfluencePhxMirror.Sync.Embeds.Vendors

  @doc """
  The hosts an operator allowed, normalised: lower case, no scheme, no `*.`

  `CM_EMBED_HOSTS=" YouTube.com , *.vimeo.com "` is two hosts, in the spelling
  the policy needs:

      iex> hosts()
      ["youtube.com", "vimeo.com"]
  """
  @spec hosts() :: [String.t()]
  def hosts do
    ConfluencePhxMirror.Settings.embed_hosts()
    |> Enum.map(&normalise/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  The `frame-src` sources for the content security policy.

  `'self'` is the caller's to add: this is only what an operator allowed. Each
  host is named twice, once on its own and once for its subdomains, which is the
  same breadth `embeddable?/1` has. A known vendor's player host is always here
  (`Vendors.frame_hosts/0`): the renderer frames that address without asking
  anybody, so the policy has to allow it or every video would be blocked by the
  reader's browser.
  """
  @spec frame_src() :: [String.t()]
  def frame_src do
    (hosts() ++ Vendors.frame_hosts())
    |> Enum.uniq()
    |> Enum.flat_map(&["https://#{&1}", "https://*.#{&1}"])
  end

  @doc """
  The address to put in a frame for an embed the site itself wrote.

  Two doors, and the second is the narrow one. An operator's list is the answer
  for *whatever somebody typed into Confluence* — `embeddable?/1`, unchanged. A
  known vendor's own **player** address needs nobody's permission, because it is
  not an arbitrary address: `Vendors` derives it from the vendor's documented
  player form, with the id checked character by character. That is what the site
  renders into `export_view` when a page author pastes a YouTube link, and a
  mirror that refused it showed a notice where the original showed a video.

  With nothing named at all, a player is framed and nothing else is:

      iex> frame_source("//www.youtube.com/embed/abc")
      {:ok, "https://www.youtube.com/embed/abc"}

      iex> frame_source("https://maps.google.com/maps?q=Atlassian")
      :error
  """
  @spec frame_source(String.t()) :: {:ok, String.t()} | :error
  def frame_source(address) when is_binary(address) do
    case embeddable?(address) do
      {:ok, src} -> {:ok, src}
      :error -> player(address)
    end
  end

  def frame_source(_address), do: :error

  defp player(address) do
    Enum.find_value(Vendors.vendors(), :error, fn vendor ->
      case Vendors.frame_source(vendor, absolute(address)) do
        {:ok, src} -> {:ok, src}
        :error -> nil
      end
    end)
  end

  @doc """
  The address as a browser on an https site reads it.

  Confluence writes a widget's frame without a scheme — `//www.youtube.com/embed/…`
  — which means "the scheme of this page", and this mirror is served over https.
  Read literally it has no scheme at all, so such a frame was not a web address.

      iex> absolute("//www.youtube.com/embed/abc")
      "https://www.youtube.com/embed/abc"

      iex> absolute("https://example.com/x")
      "https://example.com/x"
  """
  @spec absolute(String.t()) :: String.t()
  def absolute(address) when is_binary(address) do
    case String.trim(address) do
      "//" <> rest -> "https://" <> rest
      other -> other
    end
  end

  @doc """
  The address to put in a frame, when this deployment may embed it.

  `https` only, and only a host an operator named; anything else is `:error` and
  the caller shows the address instead of a frame. With `youtube.com` named:

      iex> embeddable?("https://www.youtube.com/watch?v=abc")
      {:ok, "https://www.youtube.com/watch?v=abc"}

  With nothing named, the same address is not a frame:

      iex> embeddable?("https://www.youtube.com/watch?v=abc")
      :error
  """
  @spec embeddable?(String.t()) :: {:ok, String.t()} | :error
  def embeddable?(address) when is_binary(address) do
    uri = address |> absolute() |> URI.parse()

    if embeddable_uri?(uri), do: {:ok, String.trim(absolute(address))}, else: :error
  end

  def embeddable?(_address), do: :error

  @doc """
  The address a reader may be sent to, when there is one.

  A web address and nothing else: `javascript:` and `data:` are not links, and
  a value with no scheme is not something to guess at.

      iex> linkable?("javascript:alert(1)")
      :error

      iex> linkable?("https://example.com/x")
      {:ok, "https://example.com/x"}
  """
  @spec linkable?(String.t()) :: {:ok, String.t()} | :error
  def linkable?(address) when is_binary(address) do
    uri = address |> absolute() |> URI.parse()

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "",
      do: {:ok, String.trim(absolute(address))},
      else: :error
  end

  def linkable?(_address), do: :error

  defp embeddable_uri?(%URI{scheme: "https", host: host}) when is_binary(host),
    do: allowed_host?(String.downcase(host))

  defp embeddable_uri?(_uri), do: false

  defp allowed_host?(host) do
    Enum.any?(hosts(), &(&1 == host or String.ends_with?(host, "." <> &1)))
  end

  defp normalise(host) when is_binary(host) do
    host |> String.trim() |> String.downcase() |> String.trim_leading("*.")
  end

  defp normalise(_host), do: ""
end
