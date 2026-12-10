defmodule ConfluencePhxMirror.Export.ArtifactTest do
  @moduledoc """
  One archive on disk, one build that makes it, and the folder it lives in.

  The build is what a download waits for, so the cases here are the ones a
  screen and a request both depend on: a file appears where the deployment said,
  a second ask while one is running is refused rather than doubled, a finished
  archive is offered instead of rebuilt, and a build that dies leaves nothing
  behind to download.
  """

  use ConfluencePhxMirror.DataCase, async: false

  alias ConfluencePhxMirror.Export.Artifact
  alias ConfluencePhxMirror.TestConfig

  # A registry of this test's own: the application's one keeps the real folder
  # and survives between tests.
  @server :artifact_test

  setup do
    dir = Path.join(System.tmp_dir!(), "artifact-#{System.unique_integer([:positive])}")

    start_supervised!({Artifact, name: @server, dir: dir, sweep_ms: 3_600_000})

    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, dir: dir}
  end

  describe "the folder" do
    test "is the deployment's, when it names one" do
      TestConfig.put(:export_tmp_dir, "/tmp/a-deployment-chose-this")

      assert Artifact.dir() == "/tmp/a-deployment-chose-this/confluence-mirror-exports"

      assert Artifact.path("site.zip") ==
               "/tmp/a-deployment-chose-this/confluence-mirror-exports/site.zip"
    end

    # The default is the operator's own data directory, not the OS temporary
    # folder — `ConfluencePhxMirror.Export.FolderTest` holds that rule and why it
    # is the rule. Here it only has to be the folder `Folder` names.
    test "is the export folder the deployment did not name" do
      TestConfig.put(:export_tmp_dir, nil)

      assert Artifact.dir() == ConfluencePhxMirror.Export.Folder.dir()
    end
  end

  describe "one build" do
    test "writes the archive and says how big it is", %{dir: dir} do
      assert :started = Artifact.prepare("site.zip", server: @server, build: emitting("hello"))

      assert {:ready, %{bytes: 5}} = wait_for_ready()
      assert File.read!(Path.join([dir, "confluence-mirror-exports", "site.zip"])) == "hello"
    end

    test "reports its progress while it runs" do
      test = self()

      build = fn emit ->
        emit.("first")
        # The build is a process of its own; the test holds it here so the
        # second half is written on purpose rather than whenever.
        send(test, {:half_written, self()})

        receive do
          :carry_on -> emit.(" second")
        after
          5_000 -> :never_asked
        end
      end

      assert :started = Artifact.prepare("site.zip", server: @server, build: build)
      assert_receive {:half_written, builder}, 2_000

      # The bytes on disk are the progress the screen shows, so the count has to
      # be the first batch and not the sum of everything still to come.
      assert soon(fn ->
               match?({:building, %{bytes: 5}}, Artifact.status("site.zip", @server))
             end)

      send(builder, :carry_on)

      assert {:ready, %{bytes: 12}} = wait_for_ready()
    end

    test "is refused while another one is running, and says whose it is" do
      test = self()

      build = fn emit ->
        emit.("first")
        send(test, :half_written)
        Process.sleep(2_000)
      end

      assert :started =
               Artifact.prepare("site.zip", server: @server, by: "ops@example.com", build: build)

      # The build runs in a process of its own, and a loaded machine is slow to
      # schedule it. Two seconds was enough alone and not always under load; the
      # assertion below is what the test is about, not how fast the scheduler is.
      assert_receive :half_written, 10_000

      assert {:busy, "ops@example.com"} =
               Artifact.prepare("site.zip",
                 server: @server,
                 by: "other@example.com",
                 build: build
               )
    end

    test "is not built again while the content it copied has not moved" do
      assert :started =
               Artifact.prepare("site.zip",
                 server: @server,
                 version: {:content, 1},
                 build: emitting("hello")
               )

      assert {:ready, %{version: {:content, 1}}} = wait_for_ready()

      # The same content, so the file that already exists is the answer — no
      # minute of the machine to write it again.
      assert :ready =
               Artifact.prepare("site.zip",
                 server: @server,
                 version: {:content, 1},
                 build: emitting("again")
               )
    end

    test "is built again when the content moved" do
      assert :started =
               Artifact.prepare("site.zip",
                 server: @server,
                 version: {:content, 1},
                 build: emitting("hello")
               )

      assert {:ready, _} = wait_for_ready()

      assert :started =
               Artifact.prepare("site.zip",
                 server: @server,
                 version: {:content, 2},
                 build: emitting("hello again")
               )

      assert {:ready, %{version: {:content, 2}, bytes: 11}} = wait_for_ready()
    end

    test "leaves nothing to download when it dies" do
      assert :started = Artifact.prepare("site.zip", server: @server, build: failing())

      assert soon(fn -> Artifact.status("site.zip", @server) == :absent end)
      refute File.exists?(Artifact.path("site.zip"))
    end
  end

  describe "a download" do
    test "is marked when its request arrives, and only under its own key" do
      Artifact.begin_download("first", @server)

      assert Artifact.download_started?("first", @server)
      refute Artifact.download_started?("second", @server)
    end

    test "marks nothing for a request that carried no key, or a nonsense one" do
      Artifact.begin_download(nil, @server)
      Artifact.begin_download(String.duplicate("x", 65), @server)

      refute Artifact.download_started?(nil, @server)
      refute Artifact.download_started?(String.duplicate("x", 65), @server)
      assert Artifact.status("site.zip", @server) == :absent
    end
  end

  test "forgetting the archive deletes the file and the state", %{dir: dir} do
    assert :started = Artifact.prepare("site.zip", server: @server, build: emitting("hello"))
    assert {:ready, _} = wait_for_ready()

    assert :ok = Artifact.forget(@server)

    assert Artifact.status("site.zip", @server) == :absent
    refute File.exists?(Path.join([dir, "confluence-mirror-exports", "site.zip"]))
  end

  # A build outlives a request, and it can outlive a deploy. What says it is gone
  # is its process, not the clock — a machine slow enough to spend an hour on an
  # archive is exactly the machine that must not have its file deleted mid-write.
  describe "a build whose process is gone" do
    test "is swept away, file and all", %{dir: dir} do
      sweeper = start_sweeper(dir)

      builder = start_blocked_build(sweeper)
      Process.exit(builder, :kill)
      assert soon(fn -> not Process.alive?(builder) end)

      send(sweeper, :sweep)
      _ = :sys.get_state(sweeper)

      assert Artifact.status("site.zip", sweeper) == :absent
      refute File.exists?(Path.join([dir, "confluence-mirror-exports", "site.zip"]))
    end

    test "leaves a build that is still writing alone", %{dir: dir} do
      sweeper = start_sweeper(dir)

      builder = start_blocked_build(sweeper)
      send(sweeper, :sweep)
      _ = :sys.get_state(sweeper)

      assert {:building, _} = Artifact.status("site.zip", sweeper)

      send(builder, :carry_on)
    end
  end

  # A registry whose builds are considered old the moment they exist: the point
  # of the case is the process, not the wait.
  defp start_sweeper(dir) do
    sweeper = :"sweeper_#{System.unique_integer([:positive])}"
    start_supervised!({Artifact, name: sweeper, dir: dir, sweep_ms: 3_600_000, stale_build_ms: 0})
    sweeper
  end

  # A build that writes a little and then waits for this test's permission: the
  # pid it answers with is the only thing that says whether it still runs.
  defp start_blocked_build(server) do
    test = self()

    build = fn emit ->
      emit.("half")
      send(test, {:half_written, self()})

      receive do
        :carry_on -> :ok
      after
        5_000 -> :never_asked
      end
    end

    assert :started = Artifact.prepare("site.zip", server: server, build: build)
    assert_receive {:half_written, builder}, 2_000
    builder
  end

  defp emitting(text), do: fn emit -> emit.(text) end

  defp failing, do: fn _emit -> raise "the mirror is not there" end

  defp wait_for_ready do
    status =
      soon_value(fn ->
        case Artifact.status("site.zip", @server) do
          {:ready, _} = ready -> ready
          _not_yet -> nil
        end
      end)

    assert status, "the build never reported a finished archive"
    status
  end

  defp soon(condition), do: soon_value(fn -> condition.() || nil end) != nil

  # A build is a process of its own, so its result arrives when it arrives. Two
  # seconds is longer than writing a few bytes takes by any measure that is not
  # a stop-the-world pause.
  defp soon_value(fun, tries \\ 200) do
    Enum.reduce_while(1..tries, nil, fn _attempt, _acc ->
      case fun.() do
        nil ->
          Process.sleep(10)
          {:cont, nil}

        value ->
          {:halt, value}
      end
    end)
  end
end
