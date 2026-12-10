defmodule ConfluencePhxMirror.Sync.PauseAndRefusalTest do
  @moduledoc """
  Two switches that must reach a run already reading.

  A pause and a stop are things a person flips while watching a run work; both
  used to be read only at the start, so a forty-minute run ignored them and went
  on booking thousands of calls. And a site that refuses the reads is answering
  a question, not being flaky: a run that keeps asking collects the same
  sentence until somebody notices, which is what 1,472 `403`s in one space look
  like.
  """

  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures
  import Ecto.Query

  alias ConfluencePhxMirror.Confluence.DemoSource
  alias ConfluencePhxMirror.Repo
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync
  alias ConfluencePhxMirror.Sync.SyncRun

  # The demo site, with one organ that refuses: what a space the account cannot
  # read looks like from this side.
  defmodule RefusingSource do
    @behaviour ConfluencePhxMirror.Confluence.Source

    @impl true
    defdelegate name(), to: DemoSource
    @impl true
    defdelegate kind(), to: DemoSource
    @impl true
    defdelegate spaces(opts), to: DemoSource
    @impl true
    defdelegate pages(space_key, opts), to: DemoSource
    @impl true
    defdelegate page(confluence_id, opts), to: DemoSource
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
    def comments(_confluence_id, _opts), do: {:error, {:forbidden, "you may not read this page"}}
    @impl true
    def attachments(_confluence_id, _opts),
      do: {:error, {:forbidden, "you may not read this page"}}

    @impl true
    def restrictions(_confluence_id, _opts),
      do: {:error, {:forbidden, "you may not read this page"}}

    @impl true
    def attachment_data(_attachment, _opts),
      do: {:error, {:forbidden, "you may not read this page"}}
  end

  # The demo site, pausing the mirror the first time a page is read — a person
  # pressing the switch while the run is between pages.
  defmodule PausingSource do
    @behaviour ConfluencePhxMirror.Confluence.Source

    @impl true
    defdelegate name(), to: DemoSource
    @impl true
    defdelegate kind(), to: DemoSource
    @impl true
    defdelegate spaces(opts), to: DemoSource
    @impl true
    defdelegate pages(space_key, opts), to: DemoSource
    @impl true
    defdelegate page(confluence_id, opts), to: DemoSource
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
    defdelegate attachment_data(attachment, opts), to: DemoSource
    @impl true
    defdelegate attachments(confluence_id, opts), to: DemoSource
    @impl true
    defdelegate restrictions(confluence_id, opts), to: DemoSource

    @impl true
    def comments(confluence_id, opts) do
      {:ok, _applied} = Settings.update(%{"sync.paused" => true}, {:system, "test"})
      DemoSource.comments(confluence_id, opts)
    end
  end

  # The demo site, throttling every detail read: what a site answers with when
  # the client has asked it too much for a while.
  defmodule ThrottledSource do
    @behaviour ConfluencePhxMirror.Confluence.Source

    @impl true
    defdelegate name(), to: DemoSource
    @impl true
    defdelegate kind(), to: DemoSource
    @impl true
    defdelegate spaces(opts), to: DemoSource
    @impl true
    defdelegate pages(space_key, opts), to: DemoSource
    @impl true
    defdelegate page(confluence_id, opts), to: DemoSource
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
    defdelegate attachment_data(attachment, opts), to: DemoSource

    @impl true
    def comments(_confluence_id, _opts), do: {:error, {:throttled, 42}}
    @impl true
    def attachments(_confluence_id, _opts), do: {:error, {:throttled, 42}}
    @impl true
    def restrictions(_confluence_id, _opts), do: {:error, {:throttled, 42}}
  end

  # The demo site whose *listing* answers the way both clients do when the pause
  # switch is flipped while a request is sleeping through a backoff: the read
  # ends with the switch's own sentence instead of a page.
  defmodule PausedFetchSource do
    @behaviour ConfluencePhxMirror.Confluence.Source

    @impl true
    defdelegate name(), to: DemoSource
    @impl true
    defdelegate kind(), to: DemoSource
    @impl true
    defdelegate pages(space_key, opts), to: DemoSource
    @impl true
    defdelegate page(confluence_id, opts), to: DemoSource
    @impl true
    defdelegate comments(confluence_id, opts), to: DemoSource
    @impl true
    defdelegate attachments(confluence_id, opts), to: DemoSource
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
    defdelegate attachment_data(attachment, opts), to: DemoSource

    @impl true
    def spaces(_opts), do: {:error, {:paused, "the mirror was set to stop reading"}}
  end

  # The demo site whose every detail read says the token is not accepted — an
  # expired or revoked API token, which a site answers with 401 on every call.
  defmodule ExpiredTokenSource do
    @behaviour ConfluencePhxMirror.Confluence.Source

    @impl true
    defdelegate name(), to: DemoSource
    @impl true
    defdelegate kind(), to: DemoSource
    @impl true
    defdelegate spaces(opts), to: DemoSource
    @impl true
    defdelegate pages(space_key, opts), to: DemoSource
    @impl true
    defdelegate page(confluence_id, opts), to: DemoSource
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
    defdelegate attachment_data(attachment, opts), to: DemoSource

    @impl true
    def comments(_confluence_id, _opts), do: {:error, {:unauthorized, "the token has expired"}}
    @impl true
    def attachments(_confluence_id, _opts), do: {:error, {:unauthorized, "the token has expired"}}

    @impl true
    def restrictions(_confluence_id, _opts),
      do: {:error, {:unauthorized, "the token has expired"}}
  end

  setup do
    Settings.reload()

    on_exit(fn ->
      # The settings cache outlives the sandbox transaction, so it is dropped
      # rather than re-read: `reload/0` would hand the pause to the next test.
      Settings.forget()
    end)

    demo_snapshot!()
    :ok
  end

  test "a pause turned on while a run is reading stops it at the next page" do
    assert {:ok, run} = Sync.run(:space, space_key: "ENG", source: PausingSource, force: true)

    assert run.status == "cancelled"
    assert run.error =~ "paused"
    assert Settings.sync_paused?()
  end

  # Ten refusals are not a flaky site, they are an answer. The run stops and
  # says what the answer means — the token was taken, the read was not allowed —
  # rather than reporting the same refusal for every page that follows. The row
  # is failed and the reason is handed back, because a job refused read after
  # read earns its retry.
  test "a site refusing every read stops the run, and says what it means" do
    assert {:error, message} =
             Sync.run(:space, space_key: "ENG", source: RefusingSource, force: true)

    assert message =~ "refused 10 reads in a row"
    assert message =~ "would not let it read this"
    assert message =~ "check that the connection"

    run = last_space_run()
    assert run.status == "failed"
    assert run.error =~ "refused 10 reads"
  end

  test "the pages written before a refusal storm stay in the mirror" do
    assert {:error, _message} =
             Sync.run(:space, space_key: "ENG", source: RefusingSource, force: true)

    assert Repo.aggregate(ConfluencePhxMirror.Mirror.Page, :count) > 0
    assert last_space_run().stats["pages"] > 0
  end

  # A `429` that outlived the client's retries is the site telling the client to
  # go away for a while — not twenty pages failing. The run ends as paused, keeps
  # what it wrote, and the schedule comes back to the rest.
  test "a site throttling the reads pauses the run instead of failing every page" do
    assert {:ok, run} =
             Sync.run(:space, space_key: "ENG", source: ThrottledSource, force: true)

    assert run.status == "cancelled"
    assert run.error =~ "paused: the site is throttling the mirror (429) and asked for 42s"
    assert run.error =~ "pages listed before that stay"
  end

  # A read that ends because the switch was flipped is not a failure of the
  # site: both clients answer a paused read with the switch's own sentence, and
  # a row reading "fetch failed: {:paused, …}" would send somebody looking for a
  # network problem that does not exist.
  test "a read the pause switch stopped mid-request is a paused run, not a failed one" do
    assert {:ok, run} =
             Sync.run(:space, space_key: "ENG", source: PausedFetchSource, force: true)

    assert run.status == "cancelled"
    assert run.error =~ "paused: the mirror was set to stop reading"
    refute run.error =~ "fetch failed"
  end

  # The same storm, one status apart: a site that answers 401 to every read is
  # telling the operator the token expired, and the row has to name that rather
  # than repeat the refusal of ten pages.
  test "a token the site no longer accepts stops the run, and the row says so" do
    assert {:error, message} =
             Sync.run(:space, space_key: "ENG", source: ExpiredTokenSource, force: true)

    assert message =~ "refused 10 reads in a row"
    assert message =~ "refused the credential (HTTP 401 Unauthorized)"

    run = last_space_run()
    assert run.status == "failed"
    assert run.error =~ "refused the credential"
  end

  defp last_space_run do
    Repo.one!(from r in SyncRun, where: r.mode == "space", order_by: [desc: r.id], limit: 1)
  end
end
