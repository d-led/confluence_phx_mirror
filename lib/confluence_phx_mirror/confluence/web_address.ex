defmodule ConfluencePhxMirror.Confluence.WebAddress do
  @moduledoc """
  Where a record lives on the site it was read from.

  The API answers a path, not an address — `_links.webui` is
  `/spaces/ENG/pages/12` — and the address a reader is sent to is
  `origin <> context <> path`. The origin and the context belong to the *install
  that answered*, so both are arguments here. A parser is shared by the two
  clients (a page is a page on both editions), and a parser that reaches for a
  module's own configuration is answering for whichever client happens to be
  configured *there*.

  That is the defect this module exists for. `HttpSource`'s parser read its own
  module's base URL, so a Data Center mirror of `http://localhost:8090` stored
  `https://dled.atlassian.net/wiki/spaces/ds/…` — the *Cloud* client's address,
  seeded from the operator's environment — and every "View original" in that
  mirror pointed at a site nobody was mirroring. Passing the site to the parser
  is the whole fix: the address a record carries is the address of the site it
  was read from.

  Two rules, both published by Confluence:

    * Cloud serves its wiki under `/wiki`; a Data Center install is served at the
      address the operator gave — the root, or a context path such as
      `/confluence`. The base URL says which, and a `.atlassian.net` host is a
      Cloud host.
    * A path that already carries the context is left alone, so nothing is
      prefixed twice.
  """

  @doc """
  The site a record was read from, as the record's own answer spells it.

  `_links.base` is the install's address *as that install sees it* —
  `https://site.atlassian.net/wiki` on Cloud, `http://localhost:8090` on a Data
  Center install — and it is the one value nothing has to guess: a Cloud site
  behind a custom domain, and a Data Center install behind a proxy that rewrites
  the host, both defeat any host-name rule. The configured address is the answer
  for a record that carries none.

      iex> site_of(%{"base" => "https://wiki.acme.com/wiki"}, "http://localhost:8090")
      "https://wiki.acme.com/wiki"

      iex> site_of(%{}, "http://localhost:8090")
      "http://localhost:8090"

      iex> site_of(%{"base" => ""}, "http://localhost:8090")
      "http://localhost:8090"
  """
  @spec site_of(map() | nil, String.t() | nil) :: String.t() | nil
  def site_of(links, configured) do
    case links do
      %{"base" => base} when is_binary(base) and base != "" -> base
      _no_answer -> configured
    end
  end

  @doc """
  The absolute address of `path` on the site at `base`.

      iex> url("/spaces/ENG/pages/12", "https://acme.atlassian.net")
      "https://acme.atlassian.net/wiki/spaces/ENG/pages/12"

      iex> url("/spaces/ENG/pages/12", "http://localhost:8090")
      "http://localhost:8090/spaces/ENG/pages/12"

      iex> url("/spaces/ENG/pages/12", "https://wiki.example.com/confluence")
      "https://wiki.example.com/confluence/spaces/ENG/pages/12"

      iex> url("/wiki/spaces/ENG/pages/12", "https://acme.atlassian.net")
      "https://acme.atlassian.net/wiki/spaces/ENG/pages/12"

      iex> url("https://elsewhere.example/x", "http://localhost:8090")
      "https://elsewhere.example/x"

      iex> url(nil, "http://localhost:8090")
      nil
  """
  @spec url(String.t() | nil, String.t() | nil) :: String.t() | nil
  def url(nil, _base), do: nil

  def url(path, base) when is_binary(path) do
    cond do
      String.starts_with?(path, ["http://", "https://"]) -> path
      origin(base) == "" -> path
      String.starts_with?(path, context_path(base)) -> origin(base) <> path
      true -> web_url(base) <> path
    end
  end

  @doc """
  What a browser sees as this install's home: the origin plus its context path.

      iex> web_url("https://acme.atlassian.net")
      "https://acme.atlassian.net/wiki"

      iex> web_url("http://localhost:8090/")
      "http://localhost:8090"

      iex> web_url("https://wiki.example.com/confluence/")
      "https://wiki.example.com/confluence"

      iex> web_url(nil)
      ""
  """
  @spec web_url(String.t() | nil) :: String.t()
  def web_url(nil), do: ""
  def web_url(base), do: origin(base) <> context_path(base)

  @doc """
  The scheme and host a site is served from — no path at all. Where the install
  sits below that is `context_path/1`.

      iex> origin("https://acme.atlassian.net/wiki/rest/api")
      "https://acme.atlassian.net"

      iex> origin("http://localhost:8090")
      "http://localhost:8090"

      iex> origin("http://localhost:8090/confluence")
      "http://localhost:8090"

      iex> origin(nil)
      ""
  """
  @spec origin(String.t() | nil) :: String.t()
  def origin(nil), do: ""

  def origin(base) do
    case URI.parse(to_string(base)) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        scheme <> "://" <> host <> port(uri)

      _no_host ->
        base |> to_string() |> String.trim_trailing("/")
    end
  end

  defp port(%URI{port: nil}), do: ""
  defp port(%URI{scheme: "http", port: 80}), do: ""
  defp port(%URI{scheme: "https", port: 443}), do: ""
  defp port(%URI{port: port}), do: ":" <> Integer.to_string(port)

  @doc """
  The path the site serves its wiki under: `/wiki` on Cloud, `/confluence` when
  a Data Center install was deployed there, and nothing at the root.

      iex> context_path("https://acme.atlassian.net")
      "/wiki"

      iex> context_path("http://localhost:8090")
      ""

      iex> context_path("https://wiki.example.com/confluence")
      "/confluence"

      iex> context_path("http://localhost:8090/rest/api")
      ""
  """
  @spec context_path(String.t() | nil) :: String.t()
  def context_path(nil), do: ""

  def context_path(base) do
    path =
      base
      |> to_string()
      |> URI.parse()
      |> Map.get(:path, "")
      |> to_string()
      |> String.trim_trailing("/")
      |> String.replace_suffix("/rest/api", "")

    cond do
      String.contains?(to_string(base), ".atlassian.net") -> "/wiki"
      path in ["", "/"] -> ""
      true -> path
    end
  end
end
