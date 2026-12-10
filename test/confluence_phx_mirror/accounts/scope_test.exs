defmodule ConfluencePhxMirror.Accounts.ScopeTest do
  use ConfluencePhxMirror.DataCase, async: false

  import ConfluencePhxMirror.Fixtures

  alias ConfluencePhxMirror.Accounts
  alias ConfluencePhxMirror.Accounts.Scope
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.TestConfig

  describe "whether the reader administers the mirror" do
    test "a group the site calls administrative decides it, without the account saying so" do
      TestConfig.put(:admin_groups, ["confluence-admins"])

      {:ok, _} =
        Mirror.replace_group_members("confluence-admins", [%{email: "lead@example.com"}])

      scope = Scope.for_user(user_fixture(%{email: "lead@example.com"}))

      assert Scope.admin?(scope)
      # An administrator's groups are not consulted: every question about them is
      # already answered by the fact that they administer the mirror.
      assert Scope.groups(scope) == []
    end

    # The two lists are different lists. A group an administrator grants on the
    # account screen narrows what that person may read here; it does not come
    # from the site, so it cannot make them an administrator of it.
    test "a group granted here is not a group the site called administrative" do
      TestConfig.put(:admin_groups, ["confluence-admins"])
      user = user_fixture(%{email: "reader@example.com"})
      {:ok, user} = Accounts.update_groups(user, ["Confluence-Admins"], {:system, "test"})

      scope = Scope.for_user(user)

      refute Scope.admin?(scope)
      assert "confluence-admins" in Scope.groups(scope)
    end
  end
end
