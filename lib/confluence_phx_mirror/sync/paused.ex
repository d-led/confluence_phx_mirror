defmodule ConfluencePhxMirror.Sync.Paused do
  @moduledoc """
  Raised inside a run when the mirror is set to stop reading.

  A pause is a switch a person flips on a screen, and it has to mean the run in
  flight stops reading — not that the next one will not start. The run then ends
  as `cancelled` with the pages it already wrote, and resuming reads the rest;
  nothing is half-done, because the check sits between pages and each page is
  its own transaction.

  Not a failure: the site was never asked anything wrong, and an operator who
  paused on purpose is not looking at a broken run.
  """

  defexception message: "paused: the mirror was set to stop reading"
end
