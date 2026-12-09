defmodule ConfluencePhxMirror.Sync.Relink do
  @moduledoc """
  The second chance for links that were rendered before their target arrived.

  A mirror is built a page at a time, and reading one page cannot wait for every
  other. So the first render answers a link from what the mirror holds *at that
  moment*: a target that is there becomes an internal mirror link, and one that is
  not — a page in a space nobody has chosen yet, a page later in the same listing,
  a file whose owner is read after its referrer — stays a link to the site. That
  is a working link, not a broken one, which is why the first pass is allowed to
  be incomplete.

  This is the pass that makes it temporary. After a sync has written what it
  wrote, the bodies that still name something upstream are offered the question
  again, one `href`/`src` at a time, and the ones the mirror can now answer are
  rewritten in place. Nothing else about the body is touched: a link that was
  already internal is rewritten to the same path, and a link to something nobody
  mirrored stays exactly as it was.

  Bounded on purpose (`pages_with_links/1` takes the most recently changed
  bodies): a repair that walked a 300k-page mirror every run would cost more than
  the links are worth, and the next run — or the page's own next edit — asks
  again.
  """

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Sync.Renderer

  @doc """
  Repairs the bodies that can now answer their links, and answers how many were
  written again.
  """
  @spec run(pos_integer()) :: non_neg_integer()
  def run(limit \\ 2_000) do
    Mirror.pages_with_links(limit)
    |> Enum.count(&repair/1)
  end

  defp repair(page) do
    case site_origin(page.external_url) do
      nil ->
        # No address to resolve against: the body's own links cannot be told
        # apart from ours, and guessing would rewrite what is already right.
        false

      base_url ->
        html = Renderer.relink_links(page.body_export, context(page, base_url))

        html != page.body_export and match?(:ok, Mirror.relink_body_export(page, html))
    end
  end

  defp context(page, base_url) do
    %{
      page: page,
      space_key: page.space.key,
      base_url: base_url,
      attachments: %{},
      attachment_lookup: &Mirror.attachment_ref/2,
      attachment_title_lookup: &Mirror.attachment_ref_on_page/3,
      page_lookup: &Mirror.page_ref/1
    }
  end

  defp site_origin(nil), do: nil

  defp site_origin(url) do
    uri = URI.parse(url)
    %{uri | path: nil, query: nil, fragment: nil} |> URI.to_string() |> String.trim_trailing("/")
  end
end
