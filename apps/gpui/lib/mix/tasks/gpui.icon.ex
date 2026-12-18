defmodule Mix.Tasks.Gpui.Icon do
  @shortdoc "Installs or checks the application icon (priv/branding/icon.png)"
  @moduledoc """
  Installs the application's master icon at `priv/branding/icon.png`, where GPUI finds
  it at runtime (`GPUI.Application.Icon`). Modelled on mob's `mix mob.icon`: one master
  image (mob's `icon_source.png`) from which every size a platform needs is made.

  Must be run from the project root (the directory containing `mix.exs`).

      mix gpui.icon --source PATH   # check an image and install it
      mix gpui.icon                 # check the installed icon

  The image is decoded by GPUI's native library (`gpui_native`) exactly as the running
  app decodes its icon, so an image this task accepts is one the app can show, and a
  damaged one never replaces a working icon. It must be a square PNG at least 256×256
  pixels; 1024×1024 is recommended, and a smaller one is installed with a warning. GPUI
  scales it at runtime to each window icon size, so no resized copies are written.
  """

  use Mix.Task

  @switches [source: :string]
  @target "priv/branding/icon.png"
  @minimum 256
  @recommended 1024

  @impl Mix.Task
  def run(argv) do
    {opts, _args, _invalid} = OptionParser.parse(argv, strict: @switches)

    unless File.exists?("mix.exs") do
      Mix.raise("No mix.exs found. Run mix gpui.icon from your project root.")
    end

    # The native library that decodes the image is one of the project's dependencies.
    Mix.Task.run("compile")

    case opts[:source] do
      nil ->
        unless File.exists?(@target) do
          Mix.raise("No icon at #{@target}. Install one with: mix gpui.icon --source PATH")
        end

        Mix.shell().info("Checking icon #{@target}...")
        {width, height} = check!(@target)
        Mix.shell().info("Icon OK: #{@target} (#{width}×#{height})")

      source ->
        unless File.exists?(source) do
          Mix.raise("Source file not found: #{source}")
        end

        Mix.shell().info("Installing icon from #{source}...")
        {width, height} = check!(source)
        File.mkdir_p!(Path.dirname(@target))

        unless Path.expand(source) == Path.expand(@target) do
          File.cp!(source, @target)
        end

        Mix.shell().info("Icon written to #{@target} (#{width}×#{height})")
    end
  end

  defp check!(path) do
    {width, height} =
      case GPUI.Native.Backend.check_app_icon(Path.expand(path)) do
        {:ok, {width, height}} ->
          {width, height}

        {:error, :native_backend_unavailable} ->
          Mix.raise(
            "mix gpui.icon decodes the image with GPUI's native library, which isn't " <>
              "available. Add gpui_native to the project's dependencies and compile it."
          )

        {:error, reason} ->
          Mix.raise("#{path} isn't a PNG GPUI can show: #{reason}")
      end

    cond do
      width != height ->
        Mix.raise("#{path} must be square; it is #{width}×#{height}")

      width < @minimum ->
        Mix.raise(
          "#{path} is #{width}×#{height}; an icon must be at least #{@minimum}×#{@minimum}"
        )

      width < @recommended ->
        Mix.shell().info(
          "#{IO.ANSI.yellow()}Warning: #{path} is #{width}×#{height}; #{@recommended}×#{@recommended} is recommended so large icons stay sharp.#{IO.ANSI.reset()}"
        )

      true ->
        :ok
    end

    {width, height}
  end
end
