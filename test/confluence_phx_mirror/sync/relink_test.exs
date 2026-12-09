defmodule ConfluencePhxMirror.Sync.RelinkTest do
  @moduledoc """
  Links that were rendered before their target arrived.

  A mirror is read a page — or a space — at a time, so the first render answers a
  link from what the mirror holds *then*. A page mirrored later, an attachment
  whose owner is read after its referrer, a page in a space somebody chose
  yesterday: each of those was left as a working link to the site. This is the
  pass that turns them into mirror links once the target is there, and it must
  leave alone every body it cannot answer yet.
  """

  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Confluence.DemoSource
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.Relink

  @site "https://wiki.acme.com"

  setup do
    space = space_fixture(%{key: "ENG", name: "Engineering"})
    %{space: space}
  end

  defp page(space, attrs) do
    attrs =
      attrs
      |> Enum.into(%{})
      |> Map.put_new(:external_url, @site <> "/pages/viewpage.action?pageId=1")

    page_fixture(space, attrs)
  end

  # The row a render leaves when it could not answer a link: the href it wrote,
  # the target's id, and no `target_page_id` — the "waiting" mark.
  defp waiting_on(page, target_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert_all(ConfluencePhxMirror.Mirror.Link, [
      %{
        source_page_id: page.id,
        target_page_id: nil,
        target_confluence_id: target_id,
        href: @site <> "/pages/viewpage.action?pageId=#{target_id}",
        kind: "external",
        label: "a link",
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  defp body(href), do: ~s(<p><a href="#{href}">a link</a></p>)

  test "a link the mirror can now answer becomes a mirror link", %{space: space} do
    target = page(space, confluence_id: 999, title: "Hidden", slug: "Hidden")
    referrer = page(space, confluence_id: 101, title: "Home", body_export: body(site_link(999)))
    waiting_on(referrer, 999)

    assert Relink.run([999]) == 1

    repaired = Mirror.get_page!(referrer.confluence_id)

    assert repaired.body_export =~
             ~s(href="/spaces/ENG/pages/#{target.confluence_id}/#{target.slug}")

    refute repaired.body_export =~ "viewpage.action"
  end

  test "a link to a page nobody mirrored stays exactly as it was", %{space: space} do
    referrer = page(space, confluence_id: 101, body_export: body(site_link(987_654)))
    waiting_on(referrer, 987_654)

    assert Relink.run([999]) == 0
    assert Mirror.get_page!(referrer.confluence_id).body_export == body(site_link(987_654))
  end

  # A repair pass can name thousands of bodies, so it is one of the places a run
  # spends minutes without listing a page — and the one place a stop that is only
  # a row never reached: it touched every body before anyone noticed.
  test "a run asked to stop touches no more bodies", %{space: space} do
    referrer = page(space, confluence_id: 101, body_export: body(site_link(999)))
    waiting_on(referrer, 999)
    page(space, confluence_id: 999, title: "Hidden", slug: "Hidden")

    {:ok, run} =
      %ConfluencePhxMirror.Sync.SyncRun{}
      |> ConfluencePhxMirror.Sync.SyncRun.changeset(%{
        source: "confluence-demo",
        mode: "snapshot",
        status: "running",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second),
        cancel_requested_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()

    # A stop is an exit reason, not an exception: it is how a process is told to
    # end, and the reason says why.
    assert catch_exit(Relink.run([999], run_id: run.id)) == {:sync_stop, :cancelled}

    assert Mirror.get_page!(referrer.confluence_id).body_export == body(site_link(999))
  end

  test "a body whose links all resolve is not written again", %{space: space} do
    referrer = page(space, confluence_id: 101, body_export: body(site_link(999)))
    waiting_on(referrer, 999)
    page(space, confluence_id: 999, title: "Hidden", slug: "Hidden")

    assert Relink.run([999]) == 1
    assert Relink.run([999]) == 0
  end

  # The fragment is part of the link, not decoration: a table of contents is a
  # page full of links into one page, and dropping the fragment sends every entry
  # to the top of it.
  test "a place named in the link survives the rewrite", %{space: space} do
    referrer = page(space, confluence_id: 101, body_export: body(site_link(999) <> "#Notes"))
    waiting_on(referrer, 999)
    page(space, confluence_id: 999, title: "Hidden", slug: "Hidden")

    assert Relink.run([999]) == 1

    assert Mirror.get_page!(referrer.confluence_id).body_export =~
             ~s(href="/spaces/ENG/pages/999/Hidden#Notes")
  end

  test "an attachment whose owner was read later becomes a mirror download", %{space: space} do
    owner = page(space, confluence_id: 999, title: "Owner", slug: "Owner")
    attachment = attachment_fixture(owner, %{confluence_id: "55", filename: "diagram.png"})

    referrer =
      page(space, confluence_id: 101, body_export: body("/download/attachments/999/diagram.png"))

    waiting_on(referrer, 999)

    assert Relink.run([999]) == 1

    repaired = Mirror.get_page!(referrer.confluence_id)
    assert repaired.body_export =~ attachment.confluence_id
    refute repaired.body_export =~ "/download/attachments/999/diagram.png"
  end

  defp site_link(confluence_id), do: @site <> "/pages/viewpage.action?pageId=#{confluence_id}"

  describe "a run that brings the target later" do
    setup do
      # From nothing: the demo snapshot DataCase mirrors would already hold the
      # target, and a page that is already mirrored is never rendered again.
      empty_mirror!()
      %{space: space_fixture(%{key: "ENG", name: "Engineering"})}
    end

    # The demo site, listing one page whose body links another — and only
    # listing the other once the test says the site has it. That is what a
    # partial mirror looks like: the referrer arrives in one run, its target in
    # the next.
    defmodule LaterSource do
      @behaviour ConfluencePhxMirror.Confluence.Source

      @impl true
      defdelegate name(), to: DemoSource
      @impl true
      defdelegate kind(), to: DemoSource
      @impl true
      defdelegate spaces(opts), to: DemoSource

      # The body is read again by the details pass, so the link has to be in this
      # answer too — a listing-only edit is overwritten a moment later.
      @impl true
      def page(confluence_id, opts) do
        with {:ok, dto} <- DemoSource.page(confluence_id, opts), do: {:ok, linking(dto)}
      end

      @impl true
      defdelegate comments(confluence_id, opts), to: DemoSource
      @impl true
      defdelegate attachments(confluence_id, opts), to: DemoSource
      @impl true
      defdelegate attachment_data(attachment, opts), to: DemoSource
      @impl true
      defdelegate restrictions(confluence_id, opts), to: DemoSource
      @impl true
      defdelegate space_permissions(space_key, opts), to: DemoSource
      @impl true
      defdelegate group_members(group_name, opts), to: DemoSource
      @impl true
      defdelegate user_status(account_id, opts), to: DemoSource
      @impl true
      defdelegate changed_since(since, opts), to: DemoSource
      @impl true
      defdelegate touched_since(since, opts), to: DemoSource

      @impl true
      def pages("ENG", opts) do
        with {:ok, pages} <- DemoSource.pages("ENG", opts) do
          listed =
            pages
            |> Enum.filter(&(&1.id in [1001, 1002]))
            |> Enum.reject(&(&1.id == 1002 and not with_target?()))
            |> Enum.map(&linking(&1))

          {:ok, listed}
        end
      end

      def pages(space_key, opts), do: DemoSource.pages(space_key, opts)

      defp with_target?, do: :persistent_term.get({__MODULE__, :with_target?}, false)

      # The referrer's own body, linking the page that is not there yet.
      defp linking(%{id: 1001} = dto) do
        body = %{
          storage: ~s(<p><a href="/pages/viewpage.action?pageId=1002">Architecture</a></p>),
          export_view: ~s(<p><a href="/pages/viewpage.action?pageId=1002">Architecture</a></p>)
        }

        %{dto | body: body}
      end

      defp linking(dto), do: dto
    end

    test "the earlier page is repaired once the target is mirrored" do
      {:ok, _first} = Sync.run(:space, space_key: "ENG", source: LaterSource)

      # The target is not in the mirror, so the link is a working link to the
      # site — not a broken one, and not an internal path to a page nobody has.
      assert Mirror.get_page!(1001).body_export =~ "viewpage.action?pageId=1002"
      refute Mirror.get_page!(1001).body_export =~ "/spaces/ENG/pages/1002"

      :persistent_term.put({LaterSource, :with_target?}, true)
      on_exit(fn -> :persistent_term.erase({LaterSource, :with_target?}) end)

      # The second run lists both pages; the referrer did not change, so it is
      # not rendered again — the repair at the end of the run is what fixes it.
      {:ok, _second} = Sync.run(:space, space_key: "ENG", source: LaterSource)

      assert Mirror.get_page!(1001).body_export =~ "/spaces/ENG/pages/1002/"
      refute Mirror.get_page!(1001).body_export =~ "viewpage.action"
    end
  end
end
