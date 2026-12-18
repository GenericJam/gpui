defmodule Mix.Tasks.Gpui.Icon do
  @shortdoc "Installs or checks the application icon (priv/branding/icon.png)"
  @moduledoc """
  Installs the application's master icon at `priv/branding/icon.png`, where GPUI finds
  it at runtime (`GPUI.Application.Icon`). Modelled on mob's `mix mob.icon`: one master
  image (mob's `icon_source.png`) from which every size a platform needs is made.

  Must be run from the project root (the directory containing `mix.exs`).

      mix gpui.icon --source PATH   # check an image and install it
      mix gpui.icon                 # check the installed icon

  The image must be a square PNG at least 256×256 pixels; 1024×1024 is recommended, and
  a smaller one is installed with a warning. The whole file is checked first (every
  chunk's checksum, image data that decompresses to the size the header gives), so a
  damaged or cut-off image never replaces a working icon. GPUI scales it at runtime to
  each window icon size, so no resized copies are written.
  """

  use Mix.Task

  @switches [source: :string]
  @target "priv/branding/icon.png"
  @minimum 256
  @recommended 1024
  # PNG color type => samples per pixel.
  @channels %{0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4}

  @impl Mix.Task
  def run(argv) do
    {opts, _args, _invalid} = OptionParser.parse(argv, strict: @switches)

    unless File.exists?("mix.exs") do
      Mix.raise("No mix.exs found. Run mix gpui.icon from your project root.")
    end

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
      case read_png(File.read!(path)) do
        {:ok, size} -> size
        {:error, reason} -> Mix.raise("#{path} #{reason}")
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

  # Reads the whole file as the PNG format lays it out, so a damaged or cut-off image is
  # refused before it replaces a working icon: the IHDR chunk first, every chunk's CRC,
  # image data that inflates to the size the header gives, and the IEND chunk. Returns
  # the header's size.
  defp read_png(<<137, 80, 78, 71, 13, 10, 26, 10, chunks::binary>>),
    do: read_chunks(chunks, nil, [])

  defp read_png(_other), do: {:error, "is not a PNG image"}

  defp read_chunks(
         <<length::32, type::binary-size(4), data::binary-size(length), crc::32, rest::binary>>,
         header,
         image_data
       ) do
    cond do
      :erlang.crc32(type <> data) != crc ->
        {:error, "is damaged: its #{type} chunk fails its checksum"}

      header == nil ->
        with {:ok, header} <- read_header(type, data), do: read_chunks(rest, header, [])

      type == "IDAT" ->
        read_chunks(rest, header, [data | image_data])

      type == "IEND" ->
        check_image_data(header, Enum.reverse(image_data))

      true ->
        read_chunks(rest, header, image_data)
    end
  end

  defp read_chunks(_rest, _header, _image_data), do: {:error, "is truncated"}

  defp read_header(
         "IHDR",
         <<width::32, height::32, depth, color, _compression, _filter, interlace>>
       )
       when width > 0 and height > 0 and is_map_key(@channels, color),
       do:
         {:ok,
          %{width: width, height: height, bits: depth * @channels[color], interlace: interlace}}

  defp read_header(_type, _data), do: {:error, "is not a PNG image"}

  defp check_image_data(_header, []), do: {:error, "has no image data"}

  defp check_image_data(header, image_data) do
    case inflate(image_data) do
      {:ok, raw} ->
        if header.interlace != 0 or byte_size(raw) == expected_size(header),
          do: {:ok, {header.width, header.height}},
          else: {:error, "is damaged: its image data doesn't match its size"}

      :error ->
        {:error, "is damaged: its image data doesn't decompress"}
    end
  end

  defp inflate(image_data) do
    {:ok, :zlib.uncompress(image_data)}
  rescue
    ErlangError -> :error
  end

  # Each row is a filter byte and the row's pixels, packed at the header's bit depth.
  defp expected_size(%{width: width, height: height, bits: bits}),
    do: (div(width * bits + 7, 8) + 1) * height
end
