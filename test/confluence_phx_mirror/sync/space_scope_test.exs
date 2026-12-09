defmodule ConfluencePhxMirror.Sync.SpaceScopeTest do
  @moduledoc """
  Which spaces a run may import: the deployment's own keys, plus the ones an
  administrator added — or everything, when neither names anything.
  """

  use ConfluencePhxMirror.DataCase, async: false

  @moduletag :empty_mirror

  alias ConfluencePhxMirror.Confluence.HttpSource
  alias ConfluencePhxMirror.Settings
  alias ConfluencePhxMirror.Sync.SpaceScope
  alias ConfluencePhxMirror.TestConfig

  @actor {:system, "test"}

  setup do
    Settings.reload()
    on_exit(fn -> Settings.reload() end)

    :ok
  end

  test "nobody naming anything means every space" do
    assert SpaceScope.wanted() == :all
    assert SpaceScope.import?("ENG")
    assert SpaceScope.import?("ANY-OTHER")
  end

  test "a mirror that names nothing may still run" do
    assert SpaceScope.refusal() == :ok
  end

  test "a tool that names nothing refuses: it would read the whole site" do
    TestConfig.put(:desktop_tool, true)

    assert SpaceScope.refusal() == {:error, :no_spaces_chosen}
  end

  test "a tool with a space chosen runs" do
    TestConfig.put(:desktop_tool, true)
    assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "DOCS"}, @actor)

    assert SpaceScope.refusal() == :ok
  end

  test "the deployment's own keys are the floor" do
    configured_spaces(["ENG", "OPS"])

    assert SpaceScope.wanted() == ["ENG", "OPS"]
    assert SpaceScope.import?("ENG")
    refute SpaceScope.import?("PROD")
  end

  test "the runtime list widens the deployment's and cannot narrow it" do
    configured_spaces(["ENG"])
    assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "prod, OPS"}, @actor)

    assert SpaceScope.wanted() == ["ENG", "PROD", "OPS"]
    assert SpaceScope.import?("PROD")
    assert SpaceScope.import?("ENG")
  end

  test "on its own, the runtime list is the whole whitelist" do
    assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "ENG,PROD"}, @actor)

    assert SpaceScope.wanted() == ["ENG", "PROD"]
    refute SpaceScope.import?("OPS")
  end

  test "naming one on a mirror that held everything makes it the whitelist" do
    configured_spaces(:all)
    assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "ENG"}, @actor)

    assert SpaceScope.wanted() == ["ENG"]
    refute SpaceScope.import?("OPS")
  end

  test "adding a key widens the list, and removing it takes it back" do
    configured_spaces(["ENG"])

    assert {:ok, _applied} = SpaceScope.add("prod", @actor)

    assert SpaceScope.added() == ["PROD"]
    assert SpaceScope.wanted() == ["ENG", "PROD"]

    assert {:ok, _applied} = SpaceScope.remove("PROD", @actor)

    assert SpaceScope.added() == []
    assert SpaceScope.wanted() == ["ENG"]
  end

  test "a key the deployment already fixes is not written down again" do
    configured_spaces(["ENG"])

    assert {:ok, _applied} = SpaceScope.add("eng", @actor)

    assert SpaceScope.added() == []
    assert SpaceScope.wanted() == ["ENG"]
  end

  test "removing a key the deployment fixes changes nothing" do
    configured_spaces(["ENG"])

    assert {:ok, _applied} = SpaceScope.remove("ENG", @actor)

    assert SpaceScope.wanted() == ["ENG"]
  end

  # The settings screen warns where the field is, so it asks this question: is
  # the runtime list the only thing narrowing the mirror? Emptying it would then
  # hand the mirror back to the whole site, since `[]` and `:all` are one scope.
  describe "narrowed?/0" do
    test "is true when the runtime list is the only thing naming spaces" do
      configured_spaces(:all)
      assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "ENG"}, @actor)

      assert SpaceScope.narrowed?()
    end

    test "is false when the deployment names a space of its own" do
      configured_spaces(["ENG"])
      assert {:ok, _applied} = Settings.update(%{"sync.spaces" => "PROD"}, @actor)

      refute SpaceScope.narrowed?()
    end

    test "is false when nobody has named anything, which is the whole site already" do
      refute SpaceScope.narrowed?()
    end
  end

  # `CM_SPACES` is the deployment's client's own setting (`Sites.source_config/0`),
  # and this suite's deployment is the Cloud one: an unset edition names it.
  defp configured_spaces(spaces) do
    TestConfig.put(HttpSource, spaces: spaces)
  end
end
