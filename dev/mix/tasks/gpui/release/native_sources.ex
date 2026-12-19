defmodule Mix.Tasks.Gpui.Release.NativeSources do
  @moduledoc """
  Prints the digest of gpui_native's native sources
  (`GPUI.Native.Precompiled.sources_digest/1`); with `--write`, writes it to
  `apps/gpui_native/native-sources.sha256`, beside the checksum manifest.

  The precompiled-NIF workflow publishes the file with a release's checksums, and
  `GPUI.Native.NIF` loads a precompiled artifact only for the sources it names.
  """

  use Mix.Task

  @shortdoc "Prints or writes the digest of the native sources"
  @switches [write: :boolean]

  @impl Mix.Task
  def run(args) do
    {options, []} = OptionParser.parse!(args, strict: @switches)
    root = GPUI.Maintainer.Paths.app(:gpui_native)
    digest = GPUI.Native.Precompiled.sources_digest(root)

    if options[:write] do
      File.write!(Path.join(root, GPUI.Native.Precompiled.sources_file()), digest <> "\n")
    else
      Mix.shell().info(digest)
    end
  end
end
