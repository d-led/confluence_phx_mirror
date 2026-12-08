ExUnit.start()

# `--no-start`: the tests below are about logic that does not need the release's
# supervision tree, so nothing is started for them — except the two applications
# the code under test calls into, which in a running release are already up.
#
# `bandit`: one test asks the port decision a question over a real socket.
# `req`: the port decision asks a taken port who it is, with the same client the
# app uses. Both would otherwise answer "no process" and the test would be about
# the harness rather than the code.
{:ok, _started} = Application.ensure_all_started(:bandit)
{:ok, _started} = Application.ensure_all_started(:req)

# The tool's suite runs with no plugin scripts, whatever is in the operator's own
# folder on this machine.
ConfluencePhxMirror.Plugins.load("/nonexistent/cm-plugins")

# The queue does not perform what a test queues. `config/desktop.exs` is the
# release's own configuration, so the `sync` queue really runs here — and a test
# that reads a job it just queued is then racing a worker that may have taken,
# cancelled or discarded it in the meantime. `stop_space_test` failed on CI for
# exactly that reason: the space's job had already been retired by the time
# "stop" looked for it. `:manual` is the same setting `config/test.exs` gives the
# server's suite; no case in this suite is about a job being performed.
Application.put_env(
  :confluence_phx_mirror,
  Oban,
  Application.fetch_env!(:confluence_phx_mirror, Oban) |> Keyword.put(:testing, :manual)
)
