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

  This is the pass that makes it temporary, and it costs nothing to skip: the
  mirror already records every link it failed to resolve (`links`, with the
  target's Confluence id and a null `target_page_id`), so "who was waiting for
  this page?" is an indexed question about the links that are actually waiting —
  not a walk over the mirror. When a run writes page *N*, this asks who linked
  *N* without an answer and offers those bodies the question again.

  Nothing else about a body is touched: a link that is already internal is
  rewritten to the same path, and a link to something nobody mirrored stays
  exactly as it was — and stays in the table, so it is repaired whenever the
  target finally turns up.
  """

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.Renderer

  @doc """
  Repairs the bodies that linked any of these pages and could not answer, and
  answers how many were written again.

  `confluence_ids` is what the run just wrote: those are the only arrivals that
  can turn a waiting link into an internal one.

  `opts` is the run's own options, and the only thing this pass needs from them
  is the question "has someone asked the run to stop?" — asked once per body,
  because a referrer is a page and a sweep can name thousands.
  """
  @spec run([integer()], keyword()) :: non_neg_integer()
  def run(confluence_ids, opts \\ []) do
    confluence_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> chunks()
    |> Enum.flat_map(&Mirror.unresolved_referrers/1)
    |> Enum.uniq_by(& &1.id)
    |> Enum.reduce(0, fn page, repaired ->
      Sync.stop_requested!(opts)
      if repair(page), do: repaired + 1, else: repaired
    end)
  end

  # Both databases limit how many parameters one statement may carry (Postgres
  # 65535, SQLite 32766), and a sweep passes every page it wrote.
  defp chunks(ids), do: Enum.chunk_every(ids, 500)

  defp repair(page) do
    case site_origin(page.external_url) do
      nil ->
        # No address to resolve against: the body's own links cannot be told
        # apart from ours, and guessing would rewrite what is already right.
        false

      base_url ->
        html = Renderer.relink_links(page.body_export, context(page, base_url))

        repaired? =
          html != page.body_export and match?(:ok, Mirror.relink_body_export(page, html))

        # The body now says what it could not say before, and the mirror's own
        # note of what this page was waiting for is answered with it.
        if repaired?, do: Mirror.settle_links(page)

        repaired?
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
      title_lookup: &Mirror.find_page_by_title/2,
      page_lookup: &Mirror.page_ref/1
    }
  end

  defp site_origin(nil), do: nil

  defp site_origin(url) do
    uri = URI.parse(url)
    %{uri | path: nil, query: nil, fragment: nil} |> URI.to_string() |> String.trim_trailing("/")
  end
end
