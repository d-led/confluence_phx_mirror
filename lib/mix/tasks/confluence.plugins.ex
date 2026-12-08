defmodule Mix.Tasks.Confluence.Plugins do
  @shortdoc "Lists the deployment's plugin scripts, re-reading the folder on request"

  @moduledoc """
  Shows the scripts the mirror loaded at boot, and can re-read the folder:

      mix confluence.plugins            # what is loaded now
      mix confluence.plugins --reload   # re-read the folder and say what is there

  A plugin is a folder of scripts under `CM_PLUGINS_DIR` (or `plugins/` beside
  the application); see `docs/plugins.md` and `ConfluencePhxMirror.Plugins`. A
  running server reads its folder at boot, so `--reload` changes this command's
  view, not a server's.
  """

  use Mix.Task

  alias ConfluencePhxMirror.Plugins

  @impl true
  def run(args) do
    # `app.start` so `config/runtime.exs` has been applied and the folder is the
    # one the application would read; the scripts themselves need nothing else.
    Mix.Task.run("app.start")

    if "--reload" in args do
      :ok = Plugins.load()
      Mix.shell().info("re-read #{Plugins.dir()}")
    end

    case Plugins.scripts() do
      [] ->
        Mix.shell().info("No plugin scripts: #{Plugins.dir()} holds none.")

      scripts ->
        Mix.shell().info("#{length(plugin_names(scripts))} plugin(s) from #{Plugins.dir()}:\n")

        scripts
        |> Enum.group_by(& &1.plugin)
        |> Enum.sort()
        |> Enum.each(fn {plugin, own} ->
          Enum.each(own, &Mix.shell().info("  #{plugin}  #{&1.hook}  #{short(&1.path)}"))
        end)
    end
  end

  defp plugin_names(scripts), do: scripts |> Enum.map(& &1.plugin) |> Enum.uniq()

  # The absolute path is the same for every line; the file is what differs.
  defp short(path), do: path |> Path.split() |> Enum.take(-2) |> Path.join()
end
