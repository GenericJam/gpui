defmodule Mix.Tasks.Gpui.Test.Precompiled.Stage do
  @moduledoc """
  Stages one host's workflow artifacts in RustlerPrecompiled's local cache: its
  release and `-inspect` archives, a checksum manifest naming them and the native
  sources' digest, as a published release would provide them.
  """

  use Mix.Task

  @shortdoc "Stages untagged archives for no-Cargo validation"
  @switches [archive_root: :string, target: :string, host: :string]

  @impl Mix.Task
  def run(args) do
    {options, []} = OptionParser.parse!(args, strict: @switches)
    archive_root = Keyword.get(options, :archive_root) || System.fetch_env!("ARCHIVE_ROOT")
    target = Keyword.get(options, :target) || System.fetch_env!("TARGET")
    host = Keyword.get(options, :host) || System.fetch_env!("HOST")
    variant = parse_host!(host)
    version = Mix.Project.config() |> Keyword.fetch!(:version)
    native = GPUI.Maintainer.Paths.app(:gpui_native)
    cache = Path.join(File.cwd!(), ".precompiled-cache")
    File.mkdir_p!(cache)

    checksums =
      Map.new([variant, variant <> "-inspect"], fn variant ->
        archive_name = GPUI.Maintainer.Release.Archive.archive_name(version, target, variant)
        archive = find_archive!(archive_root, archive_name)
        File.cp!(archive, Path.join(cache, archive_name))

        {archive_name,
         "sha256:" <> (:crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower))}
      end)

    File.write!(
      Path.join(native, "checksum-Elixir.GPUI.Native.NIF.exs"),
      inspect(checksums, pretty: true) <> "\n"
    )

    Mix.Task.run("gpui.release.native_sources", ["--write"])
  end

  defp find_archive!(root, archive_name) do
    root
    |> Path.expand()
    |> Path.join("**/#{archive_name}")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> case do
      [path] -> path
      [] -> Mix.raise("artifact archive not found: #{archive_name}")
      _many -> Mix.raise("artifact archive is ambiguous: #{archive_name}")
    end
  end

  defp parse_host!("vanilla"), do: "vanilla"
  defp parse_host!("gpui_component"), do: "gpui-component"
  defp parse_host!(host), do: Mix.raise("unsupported host: #{host}")
end
