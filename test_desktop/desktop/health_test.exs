defmodule ConfluencePhxMirror.Desktop.HealthTest do
  @moduledoc """
  What a refused credential does to the screens.

  "Ready" is a statement about the *configuration* — a site and a secret are
  recorded. A site that refuses them is a different state, and the one a person
  can act on: this is what remembers the refusal and what takes it away.
  """

  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Desktop.Health

  setup do
    Health.clear()
    on_exit(&Health.clear/0)
    :ok
  end

  test "a 401 or a 403 is a credential the site refused" do
    assert Health.refusal?({:unauthorized, "not permitted"})
    assert Health.refusal?({:forbidden, "denied"})
  end

  test "an outage or a missing page is not something the connection form can fix" do
    refute Health.refusal?({:transport, :timeout})
    refute Health.refusal?(:not_found)
    refute Health.refusal?({:http, 500, "boom"})
  end

  test "the refusal is remembered with the site's own words, and cleared" do
    :ok = Health.auth_refused({:unauthorized, "Basic Authentication has been disabled"})

    assert %{status: 401, detail: "Basic Authentication has been disabled"} =
             Health.auth_refused_status()

    :ok = Health.clear()
    assert Health.auth_refused_status() == nil
  end

  test "a refusal with nothing said carries no detail rather than an empty string" do
    :ok = Health.auth_refused({:forbidden, ""})

    assert %{status: 403, detail: nil} = Health.auth_refused_status()
  end
end
