defmodule ConfluencePhxMirror.Desktop.ReleaseDistributionTest do
  @moduledoc """
  Whether the release joins the Erlang distribution, decided by the release.

  A node name is fixed, so two releases with the same name cannot run on one
  host: the second dies with "the name ... seems to be in use by another Erlang
  node" before it says where it listens — which the window can only report as a
  sidecar that never answered. The tool has no peers and nothing to gain from a
  name, so its own release says `none` without being told.

  The launchers say it too (`scripts/start-desktop.sh`, the window's sidecar
  spawn), and they are not the only way a release gets started: `bin/… start` is
  a line people type. So the decision lives in `rel/env.sh.eex`, which is what
  every start goes through, and this holds it to the two answers.
  """

  use ExUnit.Case, async: true

  @template Path.expand("../../rel/env.sh.eex", __DIR__)

  test "the tool's release is a loner, whoever started it" do
    assert distribution(fake_release(desktop?: true)) == "none"
  end

  test "a server release keeps a short name, as it always had" do
    assert distribution(fake_release(desktop?: false)) == "sname"
  end

  test "a deployment that named its node is obeyed" do
    root = fake_release(desktop?: true)

    named = %{"RELEASE_DISTRIBUTION" => "name", "RELEASE_NODE" => "mirror@10.0.0.1"}

    assert distribution(root, named) == "name"
  end

  defp distribution(root, overrides \\ %{}) do
    script = ~s(. #{@template}; printf '%s' "${RELEASE_DISTRIBUTION}")

    env =
      Map.merge(
        %{
          "RELEASE_ROOT" => root,
          "PATH" => System.get_env("PATH"),
          "HOME" => System.get_env("HOME")
        },
        overrides
      )

    # The variables the template decides from are all *unset* first: the VM
    # running this test may itself have been started inside a release, and an
    # inherited answer would be the test agreeing with itself.
    unset =
      Enum.flat_map(~w(RELEASE_DISTRIBUTION RELEASE_NODE FLY_APP_NAME POD_IP), fn key ->
        if Map.has_key?(overrides, key), do: [], else: ["-u", key]
      end)

    args = unset ++ Enum.map(env, fn {key, value} -> ~s(#{key}=#{value}) end) ++ ["sh", "-c", script]

    {out, 0} = System.cmd("env", args, stderr_to_stdout: true)

    # The last line of what the template said: a named node is announced on the
    # line before (`release node: … (distribution: …)`), and that is the answer
    # this test is about.
    out |> String.split("\n") |> List.last() |> String.trim()
  end

  # A release tree as far as the decision looks at it: the application's ebin,
  # with the desktop application in it only when this is the tool's release.
  defp fake_release(opts) do
    root =
      Path.join(System.tmp_dir!(), "cm-release-#{System.unique_integer([:positive])}")

    ebin = Path.join([root, "lib", "confluence_phx_mirror-0.1.0", "ebin"])
    File.mkdir_p!(ebin)

    if Keyword.get(opts, :desktop?, false) do
      File.touch!(Path.join(ebin, "Elixir.ConfluencePhxMirror.Desktop.Application.beam"))
    end

    on_exit(fn -> File.rm_rf!(root) end)
    root
  end
end
