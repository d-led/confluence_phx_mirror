defmodule ConfluencePhxMirror.Mirror.SpaceSourceKeyTest do
  use ConfluencePhxMirror.DataCase, async: true

  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.Space

  describe "the key the mirror uses" do
    test "is upper-cased even when the site spells it otherwise" do
      {:ok, space} = Mirror.upsert_space(%{key: "ds", name: "Demonstration Space"})

      assert space.key == "DS"
    end
  end

  describe "the key the source API is asked with" do
    test "keeps the site's spelling, because Data Center routes are case-sensitive" do
      {:ok, space} =
        Mirror.upsert_space(%{key: "ds", source_key: "ds", name: "Demonstration Space"})

      assert space.key == "DS"
      assert Space.source_key(space) == "ds"
    end

    test "is the mirror's own key when the site and the mirror agree" do
      {:ok, space} = Mirror.upsert_space(%{key: "ENG", name: "Engineering"})

      assert Space.source_key(space) == "ENG"
    end
  end
end
