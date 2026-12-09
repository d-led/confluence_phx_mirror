defmodule ConfluencePhxMirrorWeb.ContentStylesTest do
  @moduledoc """
  The design tokens Confluence writes into a body, and the stylesheet's answer.

  Confluence's editor does not write a colour into `export_view`; it writes one
  of its own theme variables with a *light-theme* fallback baked in —
  `color:var(--ds-text-accent-magenta-bolder,#50253f)`. Nothing in the mirror
  defines `--ds-*` unless somebody writes it down, so the fallback wins, and that
  is how magenta from Confluence's light palette landed on this dark theme and
  read as dim brown-pink: a token the stylesheet forgets is not a missing
  nicety, it is text nobody can read.

  One captured body is the specimen, because the tokens come from the site and
  not from us. A token a body carries and this file has never seen means a line
  in `assets/css/app.css` and a line here.
  """

  use ExUnit.Case, async: true

  # Captured verbatim from a Data Center 7.13 demonstration space: coloured text
  # ("Learn the wonders of autoconvert (step 7 of 9)"), a chart's chrome and the
  # grey Confluence writes for a caption ("What is Confluence? (step 1 of 9)").
  @captured """
  <p><span style="color:var(--ds-text-accent-magenta-bolder,#50253f);">Confluence automatically transforms linked content</span></p>
  <p><span style="color:var(--ds-text-accent-blue-bolder,#09326c);"><br/></span></p>
  <p><span style="color:var(--ds-text-accent-blue,#0055cc);">So let&#39;s try it!</span></p>
  <p><span style="color:var(--ds-background-accent-gray-bolder,#626f86);">With Confluence it is easy to create</span></p>
  <p><span style="color:var(--ds-chart-gray-bold,#8590a2);"><br/></span></p>
  <p><span style="color:var(--ds-text,#172b4d);">Try it yourself:</span></p>
  """

  test "every design token a mirrored body carries has a value in the stylesheet" do
    defined = defined_tokens()

    for token <- tokens_in(@captured) do
      assert token in defined,
             "#{token} is written into mirrored bodies and has no value in assets/css/app.css"
    end
  end

  test "the specimen carries tokens no test had read before, or it proves nothing" do
    assert length(tokens_in(@captured)) > 1
  end

  defp tokens_in(html) do
    ~r/--ds-[a-z0-9-]+/
    |> Regex.scan(html)
    |> List.flatten()
    |> Enum.uniq()
  end

  # Declared, not merely used: `var(--ds-text)` in one of the rules is the thing
  # that needs a value to exist, so only `--ds-text: …` counts.
  defp defined_tokens do
    ~r/--ds-[a-z0-9-]+(?=\s*:)/
    |> Regex.scan(File.read!("assets/css/app.css"))
    |> List.flatten()
    |> MapSet.new()
  end
end
