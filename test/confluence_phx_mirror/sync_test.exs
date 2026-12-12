defmodule ConfluencePhxMirror.SyncTest do
  use ConfluencePhxMirror.DataCase, async: false

  @moduletag :empty_mirror

  import ConfluencePhxMirror.Fixtures
  import Swoosh.TestAssertions

  alias ConfluencePhxMirror.Audit.Event
  alias ConfluencePhxMirror.Blobs.Store

  alias ConfluencePhxMirror.Confluence.{
    CountingSource,
    DemoContent,
    EditedSource,
    ElsewhereSource,
    EmptyListingSource,
    HttpSource,
    NoAddressSource,
    RelabelledSource,
    RestrictedListingSource,
    SpaceDroppingSource,
    SpaceIconSource,
    TrafficSource
  }

  alias ConfluencePhxMirror.Confluence.Traffic
  alias ConfluencePhxMirror.Demo
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.{Attachment, Comment, Link, Page, Space}
  alias ConfluencePhxMirror.Notifications
  alias ConfluencePhxMirror.Notifications.{EmailWorker, Notification}
  alias ConfluencePhxMirror.QueryCounter
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.Log
  alias ConfluencePhxMirror.Sync.SpaceScope
  alias ConfluencePhxMirror.Sync.SpaceWorker
  alias ConfluencePhxMirror.TestConfig
  alias ConfluencePhxMirror.Trash

  setup do
    clean_blobs()
    on_exit(&clean_blobs/0)
    :ok
  end

  defp configured_spaces(spaces), do: TestConfig.put(HttpSource, spaces: spaces)

  defp live_space_keys do
    import Ecto.Query, only: [from: 2]

    Repo.all(from(s in Space, where: is_nil(s.deleted_at), order_by: s.key, select: s.key))
  end

  # What the old code left behind: a space row nothing has ever listed.
  defp unlisted!(space) do
    Repo.update_all(from(s in Space, where: s.id == ^space.id), set: [pages_listed_at: nil])
  end

  # The version the demo source publishes for a page, so a test about what the
  # mirror stored does not carry a copy of a number the demo legitimately bumps.
  defp published_version(confluence_id) do
    DemoContent.pages()
    |> Enum.find(&(&1.id == confluence_id))
    |> Map.fetch!(:version)
    |> Map.fetch!(:number)
  end

  describe "snapshot" do
    test "a whitelist narrows the mirror, trashing the rest rather than purging it" do
      assert {:ok, first} = Sync.run(:snapshot)
      assert first.stats["spaces"] == 2

      configured_spaces(["ENG"])

      assert {:ok, run} = Sync.run(:snapshot)

      assert run.stats["spaces"] == 1
      assert run.stats["skipped_spaces"] == 1
      assert live_space_keys() == ["ENG"]

      # The space that left the whitelist is trashed, not purged: its row stays
      # for a later listing to bring back.
      assert Repo.aggregate(Space, :count) == 2
    end

    test "a space added at runtime is mirrored on the next run, the others untouched" do
      configured_spaces(["ENG"])
      assert {:ok, first} = Sync.run(:snapshot)
      assert first.stats["spaces"] == 1

      assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "PROD"}, {:system, "test"})
      on_exit(fn -> Settings.forget() end)

      assert SpaceScope.wanted() == ["ENG", "PROD"]

      assert {:ok, run} = Sync.run(:snapshot)

      assert run.stats["spaces"] == 2
      assert live_space_keys() == ["ENG", "PROD"]
    end

    test "mirrors spaces, pages, labels, comments and attachments" do
      assert {:ok, run} = Sync.run(:snapshot)
      assert run.status == "succeeded"
      assert run.stats["spaces"] == 2
      assert run.stats["pages"] == 40

      space = Repo.get_by!(Space, key: "ENG")
      assert Repo.aggregate(from(p in Page, where: p.space_id == ^space.id), :count) == 37
      assert space.labels == ["platform"]

      page = Repo.get_by!(Page, confluence_id: 1002)
      assert page.title == "Architecture Overview"
      assert page.slug == "Architecture+Overview"
      assert page.labels == ["architecture", "design"]

      # The demo bumps a page's version whenever its body changes, so the number
      # is asked of the source rather than copied here: what is under test is that
      # the mirror stores the version the source published.
      assert page.version_number == published_version(1002)

      assert page.external_url =~ "/wiki/spaces/ENG/pages/1002/"
      assert page.body_export =~ "/attachments/ENG/1002/9001/diagram.svg"
      assert page.body_text =~ "poll"
    end

    test "a first snapshot writes no DELETE for rows a page it inserts cannot have" do
      {_run, statements} = QueryCounter.collect(fn -> Sync.run(:snapshot) end)

      written = Enum.map_join(statements, "\n", & &1.sql)

      # Labels, properties and comments of a page the mirror has just inserted
      # cascade away with it, so the statements that replace them have nothing to
      # clear on an initial import (docs/performance.md).
      refute written =~ ~s(DELETE FROM "page_labels")
      refute written =~ ~s(DELETE FROM "page_properties")
      refute written =~ ~s(DELETE FROM "comments")

      # And the pages are whole: the rows those writes would have cleared are
      # the ones this run wrote.
      page = Repo.get_by!(Page, confluence_id: 1002)
      assert page.labels == ["architecture", "design"]
      assert Repo.aggregate(from(c in Comment, where: c.page_id == ^page.id), :count) > 0
    end

    test "a body that names a mirrored space links into the mirror" do
      demo_snapshot!()

      links = Repo.get_by!(Page, confluence_id: 1006).body_export

      assert links =~ ~s(href="/spaces/PROD")
      assert links =~ ~s(href="https://demo.atlassian.net/wiki/spaces/UNKNOWN")
    end

    test "a body that mentions somebody links to their page here" do
      demo_snapshot!()

      # Jane Doe writes in the demo, so the mirror has a page for her; the
      # mention the site wrote is a link to it rather than off to the site.
      notes = Repo.get_by!(Page, confluence_id: 1007).body_export

      assert notes =~ ~s(href="/people/557058%3Ajane.doe")
      refute notes =~ "/wiki/people/"
    end

    test "stores attachment bytes outside Postgres under a readable key" do
      demo_snapshot!()

      attachment = Repo.get_by!(Attachment, confluence_id: "9001")

      assert attachment.blob_key ==
               "spaces/ENG/pages/1002/attachments/9001/diagram.svg"

      assert attachment.media_type == "image/svg+xml"
      assert {:ok, svg} = Store.read(attachment.blob_key)
      assert svg =~ "<svg"
      assert attachment.sha256 == Base.encode16(:crypto.hash(:sha256, svg), case: :lower)
    end

    test "rewrites internal links, keeps unmirrored links absolute and resolves parents" do
      demo_snapshot!()

      page = Repo.get_by!(Page, confluence_id: 1002)
      parent = Repo.get_by!(Page, confluence_id: 1001)

      assert page.parent_id == parent.id
      assert page.ancestors == [1000, 1001]

      links = Repo.all(from l in Link, where: l.source_page_id == ^page.id)

      assert Enum.any?(links, &(&1.kind == "internal" and &1.target_confluence_id == 1001))
      assert Enum.any?(links, &(&1.kind == "attachment"))

      crosslinks = Repo.get_by!(Page, confluence_id: 1006)

      assert crosslinks.body_export =~
               ~s(href="https://demo.atlassian.net/pages/viewpage.action?pageId=9999),
             "a link to a page nobody mirrored stays a link to the site: " <>
               crosslinks.body_export

      # This case failed once inside a full coverage run on a loaded box and has
      # never been reproduced since, so the failure itself carries the state that
      # would explain it: whether the target arrived, and which of this page's
      # links the mirror is still waiting to answer.
      assert crosslinks.body_export =~ ~s(href="/spaces/PROD/pages/2000/Product+Hub"),
             """
             a link to a page this run wrote is a link into the mirror:
               target 2000: #{if mirrored?(2000), do: "mirrored", else: "NOT mirrored"}
               still waiting on: #{inspect(waiting_links(crosslinks))}
             """
    end

    defp mirrored?(confluence_id), do: Repo.get_by(Page, confluence_id: confluence_id) != nil

    defp waiting_links(page) do
      Repo.all(
        from l in Link,
          where: l.source_page_id == ^page.id and is_nil(l.target_page_id),
          select: {l.kind, l.target_confluence_id}
      )
    end

    test "mirrors comments with their replies" do
      demo_snapshot!()

      reply = Repo.get_by!(Comment, confluence_id: 3002)
      parent = Repo.get_by!(Comment, confluence_id: 3001)

      assert reply.parent_id == parent.id
      assert reply.body_export =~ "Contractors"
    end

    test "audits the run, not every page it mirrors" do
      {:ok, run} = Sync.run(:snapshot, trigger: "a test, by hand")

      assert Repo.exists?(
               from e in Event,
                 where: e.action == "sync.started" and e.entity_id == ^to_string(run.id)
             )

      assert Repo.exists?(
               from e in Event,
                 where: e.action == "sync.finished" and e.entity_id == ^to_string(run.id)
             )

      refute Repo.exists?(from e in Event, where: e.action == "page.created")
      refute Repo.exists?(from e in Event, where: e.action == "attachment.mirrored")
    end

    test "the finished entry says what was indexed, and who asked for it" do
      {:ok, run} = Sync.run(:snapshot, trigger: "the admin dashboard, by ops@acme.com")

      entry =
        Repo.one!(
          from e in Event,
            where: e.action == "sync.finished" and e.entity_id == ^to_string(run.id)
        )

      # The same numbers the sync table prints, from the same function.
      assert entry.metadata["indexed"] == %{
               "listed" => run.stats["pages"],
               "changed" => run.stats["changed"],
               "unchanged" => run.stats["unchanged"],
               "details" =>
                 (run.stats["details_relisted"] || 0) +
                   (run.stats["details_caught_up"] || 0),
               "in_mirror" => run.stats["total"],
               "attachments" => run.stats["attachments"],
               "errors" => 0,
               "attempts" => 1
             }

      assert entry.metadata["scope"] == "whole site"
      assert entry.metadata["trigger"] == "the admin dashboard, by ops@acme.com"
      assert is_integer(entry.metadata["duration_ms"])
      assert entry.actor_label
    end

    test "a run of one space says which space it covered" do
      {:ok, run} = Sync.run(:space, space_key: "ENG")

      entry =
        Repo.one!(
          from e in Event,
            where: e.action == "sync.finished" and e.entity_id == ^to_string(run.id)
        )

      assert entry.metadata["scope"] == "space ENG"
    end

    # A run is what it is, whoever asked for it: the mode used to say "webhook"
    # for a page and "incremental" for a space, and the trigger had to be dug
    # out of the counters to tell the two apart from a delivery.
    test "a scoped run is stored as what it covers, with who asked for it beside it" do
      {:ok, run} =
        Sync.run(:page, confluence_id: 1002, trigger: "the admin dashboard, by ops@acme.com")

      assert run.mode == "page"
      assert run.scope == "page 1002"
      assert run.trigger == "the admin dashboard, by ops@acme.com"
      refute Map.has_key?(run.stats, "trigger"), "the trigger is a column, not a counter"
    end
  end

  describe "space icons" do
    setup do
      # The sync runs in a child of its caller, so the source reports to the
      # process that asked, not to whoever it happens to be running as.
      SpaceIconSource.listen(self())
      on_exit(&SpaceIconSource.reset/0)
      :ok
    end

    test "mirrors the icon bytes into the blob store" do
      assert {:ok, run} = Sync.run(:snapshot, source: SpaceIconSource)
      assert run.status == "succeeded"

      space = Repo.get_by!(Space, key: "ENG")

      assert space.icon_path == "/download/attachments/eng/icon"
      assert space.icon_blob_key == "spaces/ENG/icon.svg"
      assert space.icon_media_type == "image/svg+xml"

      assert {:ok, bytes} = Store.read(space.icon_blob_key)
      assert bytes == SpaceIconSource.icon_bytes(space.icon_path)
      assert space.icon_sha256 == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    end

    test "an icon that has not moved upstream is not fetched again" do
      assert {:ok, _run} = Sync.run(:snapshot, source: SpaceIconSource)
      assert_received {:space_icon, _path}
      assert_received {:space_icon, _path}

      assert {:ok, _run} = Sync.run(:snapshot, source: SpaceIconSource)

      refute_received {:space_icon, _path}
    end

    test "an icon the site will not serve is reported, and the rest of the sync lands" do
      SpaceIconSource.fail_with({:http, 404})

      assert {:ok, run} = Sync.run(:snapshot, source: SpaceIconSource)

      assert run.status == "partial"
      assert run.stats["pages"] == 40
      assert run.error =~ "icon"
      assert run.stats["errors"] != []
    end

    test "an icon that disappeared upstream takes its bytes with it" do
      assert {:ok, _run} = Sync.run(:snapshot, source: SpaceIconSource)
      blob_key = Repo.get_by!(Space, key: "ENG").icon_blob_key
      assert Store.exists?(blob_key)

      # The demo snapshot lists the same spaces, but carries no icons.
      assert {:ok, _run} = Sync.run(:snapshot, source: EditedSource)

      assert Repo.get_by!(Space, key: "ENG").icon_blob_key == nil
      refute Store.exists?(blob_key)
    end
  end

  describe "idempotency" do
    test "a second snapshot does not duplicate content or links" do
      demo_snapshot!()

      pages = Repo.aggregate(Page, :count)
      links = Repo.aggregate(Link, :count)
      attachments = Repo.aggregate(Attachment, :count)

      assert {:ok, run} = Sync.run(:snapshot)
      assert run.status == "succeeded"
      assert run.stats["pages"] == 40

      assert Repo.aggregate(Page, :count) == pages
      assert Repo.aggregate(Link, :count) == links
      assert Repo.aggregate(Attachment, :count) == attachments
    end

    test "a second snapshot reports how much it did not have to fetch" do
      demo_snapshot!()
      {:ok, _first} = Sync.run(:snapshot)

      assert {:ok, run} = Sync.run(:snapshot)

      assert run.stats["changed"] == 0
      assert run.stats["unchanged"] == 40
      assert run.stats["attachments_downloaded"] == 0
    end

    test "an unchanged page is not re-rendered or re-fetched" do
      demo_snapshot!()
      {:ok, _first} = Sync.run(:snapshot)

      before = Repo.get_by!(Page, confluence_id: 1002)

      assert {:ok, run} = Sync.run(:snapshot)

      after_sync = Repo.get_by!(Page, confluence_id: 1002)

      # The page was left exactly as it was mirrored: no new render, no
      # attachments and comments asked for again.
      assert after_sync.synced_at == before.synced_at
      assert after_sync.body_export == before.body_export
      assert run.stats["attachments"] == 0
      assert run.stats["comments"] == 0
      assert run.stats["links"] == 0
    end

    test "a page drawn by an older renderer is read again, though nothing about it moved" do
      # A rule that decides how a body is drawn can change while the page it
      # drew has not: without the revision the fix would reach only the pages
      # edited after it, and every other copy would stay wrong forever.
      demo_snapshot!()
      {:ok, _first} = Sync.run(:snapshot)

      page = Repo.get_by!(Page, confluence_id: 1002)
      {:ok, _reset} = page |> Ecto.Changeset.change(render_revision: 0) |> Repo.update()

      assert {:ok, run} = Sync.run(:snapshot)

      refreshed = Repo.get_by!(Page, confluence_id: 1002)

      assert refreshed.render_revision == Sync.Renderer.revision()
      # The same body, drawn again by the same rules, is the same bytes.
      assert refreshed.body_export == page.body_export
      assert run.stats["unchanged"] == 39
    end
  end

  describe "the address of the original" do
    test "a page whose content did not change follows the site to its new address" do
      demo_snapshot!()
      {:ok, _first} = Sync.run(:snapshot)

      page = Repo.get_by!(Page, confluence_id: 1002)
      refute page.external_url =~ ElsewhereSource.origin()

      # The same wiki, now answered at another address: every version is what it
      # was, so without the address the row would send a reader to the old site
      # for as long as the page is not edited.
      assert {:ok, run} = Sync.run(:snapshot, source: ElsewhereSource)

      moved = Repo.get_by!(Page, confluence_id: 1002)

      assert moved.external_url ==
               String.replace_prefix(
                 page.external_url,
                 "https://demo.atlassian.net",
                 ElsewhereSource.origin()
               )

      # The content moved nowhere, so the run says so and re-renders nothing.
      assert run.stats["changed"] == 0
      assert run.stats["unchanged"] == 40
      assert moved.body_export == page.body_export
      assert moved.synced_at == page.synced_at
    end

    test "a site that says nothing about the address leaves the one the row has" do
      demo_snapshot!()
      {:ok, _first} = Sync.run(:snapshot)

      page = Repo.get_by!(Page, confluence_id: 1002)
      assert page.external_url =~ "demo.atlassian.net"

      # A source with nowhere to send a reader is not a site that took the page
      # away: what the mirror does not know, it does not forget.
      assert {:ok, _run} = Sync.run(:snapshot, source: NoAddressSource)

      assert Repo.get_by!(Page, confluence_id: 1002).external_url == page.external_url
    end

    # A space's row is written once, when the site is first listed, so the same
    # move left it pointing at the address the site used to answer at.
    test "a space's address follows the site too" do
      demo_snapshot!()
      {:ok, _first} = Sync.run(:snapshot)

      space = Repo.get_by!(Space, key: "ENG")
      refute space.external_url =~ ElsewhereSource.origin()

      assert {:ok, _run} = Sync.run(:snapshot, source: ElsewhereSource)

      moved = Repo.get_by!(Space, key: "ENG")

      assert moved.external_url ==
               String.replace_prefix(
                 space.external_url,
                 "https://demo.atlassian.net",
                 ElsewhereSource.origin()
               )
    end

    # What a re-address costs the space: nothing. A snapshot reads a space's own
    # facts and so moves its `synced_at` with the run — which is why the case
    # above cannot tell a one-column write from a whole-row one — and this is the
    # write itself, where "only the address" is a fact about a single call.
    test "re-addressing a space touches its address and nothing else" do
      demo_snapshot!()
      space = Repo.get_by!(Space, key: "ENG")

      assert :ok = Mirror.refresh_space_address(space, ElsewhereSource.origin())

      moved = Repo.get_by!(Space, key: "ENG")

      assert moved.external_url == ElsewhereSource.origin()
      assert moved.synced_at == space.synced_at
      assert moved.pages_listed_at == space.pages_listed_at
      assert moved.name == space.name
    end
  end

  # A mirror spares a copy the site did not move; a person asking for a space to
  # be read again is saying the copy itself is what is stale — a renderer that
  # was corrected, an address that moved, a body that arrived half-converted.
  # Without the flag the version test answers "nothing to do" and the copy stays
  # wrong for ever.
  describe "a space read on request" do
    # The window and the admin screens ask for the mirror's own key (`ENG`), and
    # a Data Center install answers its own spelling (`eng`). The run has to find
    # the space it already holds rather than make a placeholder out of the key it
    # was asked for — which renamed the space and lost its icon and labels.
    test "finds the space however the site spells its key" do
      demo_snapshot!()
      before = Repo.get_by!(Space, key: "ENG")

      assert {:ok, _run} = Sync.run(:space, space_key: "eng", force: true)

      after_read = Repo.get_by!(Space, key: "ENG")
      assert after_read.name == before.name
      assert after_read.source_key == before.source_key
      assert Repo.get_by!(Page, confluence_id: 1002).body_export
    end

    test "re-reads pages the site did not move" do
      demo_snapshot!()
      page = Repo.get_by!(Page, confluence_id: 1002)
      scribble = "<p>the copy the site never wrote</p>"

      Repo.update_all(from(p in Page, where: p.confluence_id == 1002),
        set: [body_export: scribble]
      )

      assert {:ok, run} = Sync.run(:space, space_key: "ENG", force: true)

      assert Repo.get_by!(Page, confluence_id: 1002).body_export != scribble
      # The content moved nowhere, so the run says so: the copy was re-read, the
      # site was not found to have changed.
      assert run.stats["changed"] == 0
      assert run.stats["unchanged"] > 0
      assert Repo.get_by!(Page, confluence_id: 1002).version_number == page.version_number
    end

    test "an ordinary read leaves a copy the site did not move" do
      demo_snapshot!()
      scribble = "<p>the copy the site never wrote</p>"

      Repo.update_all(from(p in Page, where: p.confluence_id == 1002),
        set: [body_export: scribble]
      )

      assert {:ok, _run} = Sync.run(:space, space_key: "ENG")

      assert Repo.get_by!(Page, confluence_id: 1002).body_export == scribble
    end

    # The flag reaches a run through a job, so the job is where "the person
    # pressed re-read" becomes "read every page": a worker that dropped it would
    # leave every press above doing nothing, and no test of `Sync` would notice.
    test "a space job marked force lands the flag in the run" do
      demo_snapshot!()
      scribble = "<p>the copy the site never wrote</p>"

      Repo.update_all(from(p in Page, where: p.confluence_id == 1002),
        set: [body_export: scribble]
      )

      job = %Oban.Job{id: nil, args: %{"space_key" => "ENG", "force" => true}}

      assert :ok = SpaceWorker.perform(job)
      assert Repo.get_by!(Page, confluence_id: 1002).body_export != scribble
    end
  end

  describe "spaces the mirror has not read" do
    test "a space that appears on the site is mirrored by the next incremental run" do
      # The mirror is built from a site that does not have PROD yet.
      TestConfig.put(SpaceDroppingSource, drop: ["PROD"])

      assert {:ok, _first} = Sync.run(:snapshot, source: SpaceDroppingSource)
      assert live_space_keys() == ["ENG"]

      # The site has it now, and nothing about it moved inside an incremental
      # run's window: only the space list can say it exists.
      assert {:ok, run} = Sync.run(:incremental)

      assert run.stats["spaces_discovered"] == 1
      assert live_space_keys() == ["ENG", "PROD"]
      assert Repo.get_by(Page, confluence_id: 2001).space_id == Mirror.get_space_by_key("PROD").id
    end

    test "a space whose listing was never read is read, not believed half-way" do
      # What the old code left behind: a space row made by one changed page,
      # holding a fraction of the space, with nothing to say so.
      {:ok, _snapshot} = Sync.run(:snapshot)
      prod = Mirror.get_space_by_key("PROD")
      Repo.delete_all(from(p in Page, where: p.space_id == ^prod.id))
      unlisted!(prod)

      assert {:ok, run} = Sync.run(:incremental)

      assert run.stats["spaces_discovered"] == 1
      assert Repo.aggregate(from(p in Page, where: p.space_id == ^prod.id), :count) > 1
      assert %{pages_listed_at: %DateTime{}} = Mirror.get_space_by_key("PROD")
    end

    test "a space that has been listed is not listed again" do
      {:ok, _snapshot} = Sync.run(:snapshot)

      assert {:ok, run} = Sync.run(:incremental)

      assert run.stats["spaces_discovered"] == 0
    end
  end

  describe "identities and groups" do
    test "a people run reads memberships and statuses, and lists no page" do
      assert {:ok, _snapshot} = Sync.run(:snapshot)
      pages = Repo.aggregate(Page, :count)

      assert {:ok, run} = Sync.run(:people)

      assert run.mode == "people"
      assert run.scope == "identities and groups"
      # Nothing was listed or re-read: the mirror holds the same pages, and the
      # run says it did no page work at all.
      assert Repo.aggregate(Page, :count) == pages
      assert run.stats["pages"] == 0
      assert run.stats["changed"] == 0
      assert run.stats["group_members"] > 0
      assert run.stats["accounts"] > 0
    end
  end

  describe "page sync" do
    test "picks up a page that changed upstream, bumps the version and reindexes it" do
      demo_snapshot!()
      before = Repo.get_by!(Page, confluence_id: 1002)

      assert {:ok, run} = Sync.run(:page, confluence_id: 1002, source: EditedSource)
      assert run.status == "succeeded"

      after_sync = Repo.get_by!(Page, confluence_id: 1002)

      assert after_sync.version_number == before.version_number + 1
      assert after_sync.version_message == EditedSource.edit_note()
      assert after_sync.body_export =~ "Edited in Confluence"
      assert after_sync.body_text =~ "Edited in Confluence"
      assert run.stats["pages"] == 1
    end

    test "returns an error when the page does not exist" do
      assert {:error, message} = Sync.run(:page, confluence_id: 999_999)
      assert message =~ "not_found"
    end

    test "a page whose labels the site changed is relabelled, and its listing follows" do
      demo_snapshot!()

      assert {:ok, _run} = Sync.run(:snapshot, source: RelabelledSource)

      assert Repo.get_by!(Page, confluence_id: 1002).labels == RelabelledSource.labels()

      listing = Mirror.labels_in_space(Mirror.get_space_by_key("ENG").id)
      assert {"release", 1} in listing
      # The label the page no longer carries went with it: no page here has it.
      refute Enum.any?(listing, fn {name, _count} -> name == "design" end)
    end

    test "a re-read page whose labels did not change writes no label rows" do
      demo_snapshot!()

      {_run, statements} =
        QueryCounter.collect(fn -> Sync.run(:page, confluence_id: 1002, force: true) end)

      written = fn table_and_verb ->
        Enum.any?(statements, &String.contains?(&1.sql, table_and_verb))
      end

      refute written.("DELETE FROM \"page_labels\"")
      refute written.("INSERT INTO \"page_labels\"")
      assert Repo.get_by!(Page, confluence_id: 1002).labels == ["architecture", "design"]
    end

    # The chunk's presence read says which pages hold property rows, and a page it
    # says holds none is not asked to clear them. The other half of that bargain
    # is this: a page that does hold them still loses the ones the site dropped.
    test "a page whose property macro the site dropped loses its property rows" do
      demo_snapshot!()
      page = Repo.get_by!(Page, confluence_id: 1002)

      assert page |> Mirror.properties() |> Enum.map(& &1.key) |> Enum.sort() == [
               "Owner",
               "Status"
             ]

      # The edited body replaces the export view, which carries no properties macro.
      assert {:ok, _run} = Sync.run(:page, confluence_id: 1002, source: EditedSource)

      assert Mirror.properties(Repo.get_by!(Page, confluence_id: 1002)) == []
    end
  end

  describe "live docs" do
    test "a copy younger than the floor costs no request at all" do
      demo_snapshot!()
      live_doc(1002)

      assert {:ok, run} = read_page(1002)

      refute_received {:page_read, 1002}
      assert run.stats["unchanged"] == 1
      assert Repo.get_by!(Page, confluence_id: 1002).version_message != EditedSource.edit_note()
    end

    test "a resync on the page means now, whatever the floor says" do
      demo_snapshot!()
      live_doc(1002)

      assert {:ok, run} = read_page(1002, force: true)

      assert_received {:page_read, 1002}
      assert run.stats["changed"] == 1
    end

    test "a live doc older than the floor is read again" do
      demo_snapshot!()
      live_doc(1002, DateTime.add(DateTime.utc_now(), -Settings.live_doc_refresh_seconds() - 1))

      assert {:ok, run} = read_page(1002)

      assert_received {:page_read, 1002}
      assert run.stats["changed"] == 1
    end

    test "a page that embeds a database is left alone inside the floor" do
      demo_snapshot!()
      embeds(1002)

      assert {:ok, run} = read_page(1002)

      refute_received {:page_read, 1002}
      assert run.stats["unchanged"] == 1
    end

    test "a page that embeds a database is read again past the floor" do
      demo_snapshot!()
      embeds(1002, DateTime.add(DateTime.utc_now(), -Settings.live_doc_refresh_seconds() - 1))

      assert {:ok, run} = read_page(1002)

      assert_received {:page_read, 1002}
      assert run.stats["changed"] == 1
    end

    test "an ordinary page is still read whenever the site says it changed" do
      demo_snapshot!()

      assert {:ok, _run} = read_page(1002)

      assert_received {:page_read, 1002}
    end

    defp read_page(confluence_id, opts \\ []) do
      Sync.run(
        :page,
        Keyword.merge(
          [confluence_id: confluence_id, source: CountingSource, report_reads_to: self()],
          opts
        )
      )
    end

    defp live_doc(confluence_id, synced_at \\ nil) do
      synced_at = synced_at || DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(p in Page, where: p.confluence_id == ^confluence_id),
        set: [subtype: "live", synced_at: synced_at]
      )
    end

    # A page whose body draws content with a version of its own — a database, a
    # board, a deck. Only the flag and the read time matter to the decision.
    defp embeds(confluence_id, synced_at \\ nil) do
      synced_at = synced_at || DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(p in Page, where: p.confluence_id == ^confluence_id),
        set: [live_embeds: true, synced_at: synced_at]
      )
    end
  end

  describe "page_attrs" do
    test "a body that embeds content with a version of its own is marked" do
      embed = ~s(<ac:structured-macro ac:name="native-embed:database"></ac:structured-macro>)

      assert Sync.page_attrs(dto(embed))[:live_embeds]
    end

    test "an ordinary body is not marked" do
      refute Sync.page_attrs(dto("<p>prose</p>"))[:live_embeds]
    end

    test "a source that answers no storage is not marked" do
      refute Sync.page_attrs(dto(nil))[:live_embeds]
    end

    defp dto(storage) do
      %{
        id: 1,
        type: "page",
        status: "current",
        title: "Mirror check",
        body: %{storage: storage},
        version: %{number: 1, message: "", by: %{display_name: "A", account_id: "acct"}},
        ancestors: [],
        url: "https://acme.test/wiki/pages/1",
        created_at: nil,
        updated_at: nil
      }
    end
  end

  describe "notifications" do
    test "subscribers of a page receive an e-mail after an update" do
      demo_snapshot!()
      user = user_fixture(%{email: "reader@example.com"})
      page = Repo.get_by!(Page, confluence_id: 1002)

      {:ok, _} = Notifications.subscribe(user, "page", page.id)

      assert {:ok, _run} = Sync.run(:page, confluence_id: 1002, source: EditedSource)

      notification = Repo.one!(from n in Notification, where: n.user_id == ^user.id)
      assert notification.subject =~ "Architecture Overview"
      assert notification.body =~ "/spaces/ENG/pages/1002/Architecture+Overview"

      assert_enqueued(worker: EmailWorker)
      assert :ok = perform_job(EmailWorker, %{"user_id" => notification.user_id})

      assert_email_sent(fn email ->
        assert email.subject == notification.subject
        assert email.text_body =~ "Architecture Overview"
      end)

      assert Repo.get!(Notification, notification.id).delivered_at
    end

    test "an unchanged page does not notify" do
      demo_snapshot!()
      user = user_fixture(%{email: "quiet@example.com"})
      page = Repo.get_by!(Page, confluence_id: 1002)
      {:ok, _} = Notifications.subscribe(user, "space", page.space_id)

      assert {:ok, _run} = Sync.run(:page, confluence_id: 1002)
      refute Repo.exists?(from n in Notification, where: n.user_id == ^user.id)
    end

    # A snapshot notifies page by page, and the subscribers of the whole batch are
    # read once: the page watched *through its space* and the page watched
    # *through itself* both have to come out of that one read.
    test "a snapshot notifies the watchers of a page and of its space" do
      demo_snapshot!()
      page = Repo.get_by!(Page, confluence_id: 1002)

      through_page = user_fixture(%{email: "page@example.com"})
      through_space = user_fixture(%{email: "space@example.com"})

      {:ok, _} = Notifications.subscribe(through_page, "page", page.id)
      {:ok, _} = Notifications.subscribe(through_space, "space", page.space_id)

      # A source that moves the listing's version, which is what makes a snapshot
      # read the page at all.
      assert {:ok, _run} = Sync.run(:snapshot, source: RelabelledSource)

      notified =
        Repo.all(from n in Notification, where: n.user_id in ^[through_page.id, through_space.id])

      assert Enum.sort(Enum.map(notified, & &1.user_id)) ==
               Enum.sort([through_page.id, through_space.id])

      assert Enum.all?(notified, &(&1.subject =~ "Architecture Overview"))
    end
  end

  describe "dynamic content" do
    test "bakes label listings and property reports into the page and its search text" do
      demo_snapshot!()
      page = Repo.get_by!(Page, confluence_id: 1003)

      assert page.body_export =~ "Content by label: architecture"
      assert page.body_export =~ ~s(href="/spaces/ENG/pages/1002/Architecture+Overview")
      assert page.body_export =~ "Page properties report"
      assert page.body_export =~ "Platform"
      assert page.body_text =~ "Page properties report"
    end

    # Both macros ask their question as CQL, which the tool's SQLite answers
    # with a notice instead (`Search.Lite`).
    @tag :postgres_only
    test "draws the tree, the recent list and the report a page asks for" do
      demo_snapshot!()

      document = Floki.parse_fragment!(Repo.get_by!(Page, confluence_id: 1003).body_export)

      # The marker names another page as its root, so an empty tree would mean the
      # root was never resolved; this page has no children of its own.
      assert "Macros Gallery" in texts(document, "ul.mirror-tree li a")
      assert "Recently updated" in texts(document, "p.mirror-dynamic-heading")
      assert "Last modified" in texts(document, "thead th")

      # The excerpt this page includes is another page's words, in this one.
      assert Floki.text(document) =~ "read-only cache"

      # One author per page is what a sync reads, so the list counts pages.
      assert "Contributors" in texts(document, "p.mirror-dynamic-heading")
    end

    @tag :postgres_only
    test "the product home lists the space's blog posts" do
      demo_snapshot!()

      document = Floki.parse_fragment!(Repo.get_by!(Page, confluence_id: 2000).body_export)

      assert "Blog posts" in texts(document, "p.mirror-dynamic-heading")
      assert "Release 2.0" in texts(document, "ul.mirror-dynamic-list a")
    end

    test "lists a page's own files, linked at their mirrored bytes" do
      demo_snapshot!()

      document = Floki.parse_fragment!(Repo.get_by!(Page, confluence_id: 1005).body_export)

      assert "/attachments/ENG/1005/9007/diagram.svg" in hrefs(document, "ul.mirror-files a")
    end

    defp texts(document, selector),
      do: document |> Floki.find(selector) |> Enum.map(&Floki.text/1)

    defp hrefs(document, selector),
      do:
        document
        |> Floki.find(selector)
        |> Enum.map(&Floki.attribute(&1, "href"))
        |> List.flatten()
  end

  describe "deletions" do
    test "pages missing from a space snapshot are marked deleted but kept for audit" do
      demo_snapshot!()
      space = Repo.get_by!(Space, key: "ENG")
      page = Repo.get_by!(Page, confluence_id: 1009)

      assert Mirror.mark_missing_deleted(space, [1000, 1001, 1002]) >= 1

      deleted = Repo.get!(Page, page.id)
      assert deleted.deleted_at
      assert {:error, :not_found} = Mirror.find_page(1009)
    end

    test "an empty listing from the source never wipes a space" do
      demo_snapshot!()
      pages_before = Repo.aggregate(Page, :count)

      assert {:ok, run} = Sync.run(:snapshot, source: EmptyListingSource)

      assert run.status == "partial"
      assert run.error =~ "empty_listing_kept_existing_pages"
      assert Repo.aggregate(Page, :count) == pages_before
    end

    test "a token that stops seeing most of a space flags the pages and deletes nothing" do
      demo_snapshot!()
      held = Repo.aggregate(Page, :count)

      TestConfig.put(RestrictedListingSource, restricted: ["ENG"])

      assert {:ok, run} = Sync.run(:snapshot, source: RestrictedListingSource)

      # Nothing is trashed, nothing is purged, and every page is still served:
      # the pages exist upstream and only became invisible to the token, which
      # a listing cannot tell apart from a deletion.
      assert Repo.aggregate(Page, :count) == held
      assert {:ok, _page} = Mirror.find_page(Demo.open_page_number())

      # What changes is that a person is told, and the pages wait in review.
      assert run.status == "partial"
      assert run.error =~ "listing_shrank"
      assert Mirror.count_absent() > 0
    end

    test "space mode re-reads one space and leaves the others alone" do
      demo_snapshot!()

      assert {:ok, run} = Sync.run(:space, space_key: "PROD")

      assert run.status == "succeeded"
      assert run.stats["spaces"] == 1
      assert {:ok, _page} = Mirror.find_page(2001)
      assert {:ok, _page} = Mirror.find_page(1002)
    end

    test "incremental mode only touches pages that changed upstream" do
      demo_snapshot!()

      assert {:ok, run} =
               Sync.run(:incremental, since: DateTime.add(DateTime.utc_now(), -60, :second))

      assert run.status == "succeeded"
      assert run.stats["pages"] == 0
    end

    test "a page that comes back is served again on the next sync" do
      demo_sync!()
      space = Repo.get_by!(Space, key: "ENG")
      page = Repo.get_by!(Page, confluence_id: 1009)

      assert {:ok, _trashed} = Trash.trash_page({:system, "a test"}, page, space)
      assert {:error, :not_found} = Mirror.find_page(1009)

      demo_sync!()

      assert {:ok, back} = Mirror.find_page(1009)
      assert back.deleted_at == nil, "the site lists it, so it is live again"
      assert back.deleted_reason == nil, "and the reason it was deleted is gone with it"
      assert {:ok, _page} = Mirror.find_page(1009)
    end

    test "a page an administrator trashed is not resurrected by a sync" do
      demo_sync!()
      page = Repo.get_by!(Page, confluence_id: 1009)

      assert {:ok, _trashed} = Mirror.mark_deleted(1009, "manual")

      demo_sync!()

      assert {:error, :not_found} = Mirror.find_page(1009), "a person's decision outlives a sync"
      assert Repo.get!(Page, page.id).deleted_reason == "manual"
    end

    test "a page the site lists again is no longer reported absent" do
      demo_sync!()
      space = Repo.get_by!(Space, key: "ENG")

      {_marked, 0} = Mirror.mark_absent(space, [1000, 1001, 1002])
      assert {:ok, absent} = Mirror.find_page(1009)
      assert absent.absent_since

      demo_sync!()

      assert {:ok, back} = Mirror.find_page(1009)
      assert back.absent_since == nil, "we just read it, so it is not missing"
      assert Mirror.absent_pages() == []
    end
  end

  describe "the account of a run's calls" do
    setup do
      Log.clear()
      on_exit(&Traffic.reset/0)
      :ok
    end

    test "a run ends with what its calls to Confluence cost" do
      assert {:ok, _run} = Sync.run(:snapshot, source: TrafficSource)

      assert %{kind: :http_summary, message: message} = summary_entry()
      assert message =~ "http: 1 call · 512 B · avg 12 ms"
    end

    test "the account covers one run, not the run before it" do
      Traffic.request(200, 900, 1_000_000)

      assert {:ok, _run} = Sync.run(:snapshot)

      assert Traffic.summary().requests == 0
      refute summary_entry()
    end
  end

  defp summary_entry, do: Log.entries() |> Enum.find(&(&1.kind == :http_summary))
end
