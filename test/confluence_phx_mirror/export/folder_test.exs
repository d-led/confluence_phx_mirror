defmodule ConfluencePhxMirror.Export.FolderTest do
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Export.Folder
  alias ConfluencePhxMirror.TestConfig

  # The installer's own folder, as the module computes it: the operator's data
  # directory rather than a place the machine clears on its own schedule.
  @data_home :filename.basedir(:user_data, "confluence_phx_mirror") |> to_string()

  describe "where an export writes" do
    test "a folder the deployment named is the one used" do
      TestConfig.put(:export_tmp_dir, "/a/deployment/chose-this")

      assert Folder.dir() == "/a/deployment/chose-this/confluence-mirror-exports"
    end

    # "the temporary directory" is the answer this module exists to stop giving:
    # an archive somebody asked for should outlive a housekeeping sweep, and on
    # some systems the temp directory is a different disk from the data.
    test "without a word from the deployment it lives with the operator's data" do
      TestConfig.with([export_tmp_dir: nil], fn ->
        refute String.starts_with?(Folder.dir(), System.tmp_dir!())
        assert String.starts_with?(Folder.dir(), @data_home)
      end)
    end

    test "asking where it is does not create it" do
      TestConfig.put(:export_tmp_dir, Path.join(System.tmp_dir!(), "never-created-#{unique()}"))

      refute File.exists?(Folder.dir())
    end
  end

  defp unique, do: System.unique_integer([:positive])
end
