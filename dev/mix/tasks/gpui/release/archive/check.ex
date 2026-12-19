defmodule Mix.Tasks.Gpui.Release.Archive.Check do
  @moduledoc """
  Validates one RustlerPrecompiled archive for its target and variant (`vanilla`,
  `gpui-component`, `vanilla-inspect` or `gpui-component-inspect`).
  """

  use Mix.Task

  @shortdoc "Validates one native release archive"
  @switches [archive: :string, target: :string, variant: :string, version: :string]

  @impl Mix.Task
  def run(args) do
    {options, []} = OptionParser.parse!(args, strict: @switches)

    archive = Keyword.get(options, :archive) || System.fetch_env!("ARCHIVE")

    GPUI.Maintainer.Release.Archive.check!(archive,
      target: Keyword.fetch!(options, :target),
      variant: Keyword.fetch!(options, :variant),
      version: Keyword.fetch!(options, :version)
    )
  end
end
