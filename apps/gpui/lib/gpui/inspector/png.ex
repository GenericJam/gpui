defmodule GPUI.Inspector.PNG do
  @moduledoc """
  Reads and writes PNG images in plain Elixir (`:zlib` and binaries), so screenshots can
  be compared wherever GPUI runs, with or without the native library.

  `decode/1` reads non-interlaced 8-bit grayscale, grayscale with alpha, RGB and RGBA
  images, every row filter and a grayscale or RGB image's transparent color (tRNS)
  included, into RGBA pixels; `encode/3` writes RGBA pixels. Palette, 16-bit and
  interlaced images, and damaged ones (a chunk whose CRC doesn't match, image data of
  the wrong size, an unknown row filter), are refused with a reason.

  Animated PNGs (APNG, which browsers play in an `<img>`): `write_animation/2` writes
  one from PNG frames, taking their compressed image data as it is (no decoding), so a
  long recording is written a frame at a time; `decode_animation/1` reads one back.
  """

  import Bitwise

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  @typedoc "Pixels as RGBA bytes, row after row from the top-left."
  @type image :: %{width: pos_integer(), height: pos_integer(), pixels: binary()}

  # Color type => bytes per pixel, at 8 bits a channel.
  @channels %{0 => 1, 2 => 3, 4 => 2, 6 => 4}

  @doc "The image in `png`, as RGBA pixels."
  @spec decode(binary()) :: {:ok, image()} | {:error, String.t()}
  def decode(<<@signature, chunks::binary>>) do
    with {:ok, found} <- chunks(chunks, %{ihdr: nil, idat: [], trns: nil}),
         {:ok, %{width: width, height: height, color: color, bpp: bpp}} <- header(found.ihdr),
         {:ok, key} <- transparency(found.trns, color),
         {:ok, data} <- inflate(found.idat),
         :ok <- data_size(data, (width * bpp + 1) * height),
         {:ok, raw} <- unfilter(data, width * bpp, bpp, height) do
      {:ok, %{width: width, height: height, pixels: rgba(raw, color, key)}}
    end
  end

  def decode(_other), do: {:error, "not a PNG"}

  @doc "As `decode/1`, raising `ArgumentError` on what it can't read."
  @spec decode!(binary()) :: image()
  def decode!(png) do
    case decode(png) do
      {:ok, image} -> image
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc "A PNG of `width` × `height` RGBA `pixels`."
  @spec encode(binary(), pos_integer(), pos_integer()) :: binary()
  def encode(pixels, width, height)
      when is_binary(pixels) and byte_size(pixels) == width * height * 4 do
    stride = width * 4
    # Filter type 0 on every row: screenshots are flat enough that deflate alone does well.
    raw = for <<row::binary-size(^stride) <- pixels>>, do: [0, row]

    IO.iodata_to_binary([
      @signature,
      chunk("IHDR", <<width::32, height::32, 8, 6, 0, 0, 0>>),
      chunk("IDAT", :zlib.compress(raw)),
      chunk("IEND", "")
    ])
  end

  defp chunk(type, data),
    do: [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]

  ## Animation

  @typedoc "A frame: a PNG (binary, or `{:file, path}` read when written) and how long it shows."
  @type frame :: {binary() | {:file, Path.t()}, non_neg_integer()}

  @doc """
  Writes an animated PNG to `path` that shows `frames` in order, each `{png, delay_ms}`,
  looping forever. Each frame is drawn at the top-left of a canvas as large as the
  largest one (a smaller frame leaves the rest transparent). 8-bit RGBA frames, as
  `encode/3` and window captures write them, are copied without decoding; others are
  decoded and encoded again. Frames given as files are read one at a time. Delays are
  whole milliseconds, kept to the millisecond up to 65535 ms and coarser beyond.
  """
  @spec write_animation(Path.t(), [frame(), ...]) :: :ok | {:error, String.t()}
  def write_animation(path, [_ | _] = frames) do
    with {:ok, sizes} <- frame_sizes(frames) do
      width = sizes |> Enum.map(&elem(&1, 0)) |> Enum.max()
      height = sizes |> Enum.map(&elem(&1, 1)) |> Enum.max()
      # The first frame is also the image viewers without APNG show, when it fills the
      # canvas; otherwise that image is an empty canvas outside the animation.
      animation = %{
        width: width,
        height: height,
        first_is_default?: hd(sizes) == {width, height},
        dispose: if(Enum.all?(sizes, &(&1 == {width, height})), do: 0, else: 1)
      }

      path
      |> File.open([:write, :binary, :raw], &write_frames(&1, frames, animation))
      |> case do
        {:ok, :ok} ->
          :ok

        {:ok, {:error, reason}} ->
          _ = File.rm(path)
          {:error, reason}

        {:error, reason} ->
          {:error, "can't write #{path}: #{:file.format_error(reason)}"}
      end
    end
  end

  defp write_frames(file, frames, %{width: width, height: height} = animation) do
    IO.binwrite(file, [
      @signature,
      chunk("IHDR", <<width::32, height::32, 8, 6, 0, 0, 0>>),
      chunk("acTL", <<length(frames)::32, 0::32>>)
    ])

    unless animation.first_is_default? do
      IO.binwrite(file, chunk("IDAT", blank_idat(width, height)))
    end

    frames
    |> Enum.with_index()
    |> Enum.reduce_while(0, &write_frame(file, &1, &2, animation))
    |> case do
      {:error, reason} ->
        {:error, reason}

      _sequence ->
        IO.binwrite(file, chunk("IEND", ""))
        :ok
    end
  end

  # A frame's fcTL and its image data: the IDAT when the first frame is the default image,
  # else fdAT. Returns the next sequence number.
  defp write_frame(file, {{png, delay_ms}, index}, sequence, animation) do
    case frame_data(png) do
      {:ok, w, h, data} ->
        {num, den} = delay_fraction(max(delay_ms, 0))

        control =
          <<sequence::32, w::32, h::32, 0::32, 0::32, num::16, den::16, animation.dispose, 0>>

        if index == 0 and animation.first_is_default? do
          IO.binwrite(file, [chunk("fcTL", control), chunk("IDAT", data)])
          {:cont, sequence + 1}
        else
          IO.binwrite(file, [
            chunk("fcTL", control),
            chunk("fdAT", <<sequence + 1::32, data::binary>>)
          ])

          {:cont, sequence + 2}
        end

      {:error, reason} ->
        {:halt, {:error, "frame #{index + 1}: #{reason}"}}
    end
  end

  # A delay as fcTL's 16-bit numerator and denominator (seconds): milliseconds while they
  # fit, then coarser units, so a frame held for minutes stays that long.
  defp delay_fraction(ms) when ms <= 65_535, do: {ms, 1000}
  defp delay_fraction(ms) when ms <= 655_350, do: {round(ms / 10), 100}
  defp delay_fraction(ms) when ms <= 6_553_500, do: {round(ms / 100), 10}
  defp delay_fraction(ms), do: {min(round(ms / 1000), 65_535), 1}

  # Each frame's {width, height}, from its header alone.
  defp frame_sizes(frames) do
    Enum.reduce_while(Enum.with_index(frames, 1), {:ok, []}, fn {{png, _delay}, index},
                                                                {:ok, sizes} ->
      case png |> png_head() |> head_size() do
        {:ok, size} -> {:cont, {:ok, [size | sizes]}}
        {:error, reason} -> {:halt, {:error, "frame #{index}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, sizes} -> {:ok, Enum.reverse(sizes)}
      error -> error
    end
  end

  # The signature and IHDR chunk: a PNG's first 33 bytes.
  defp png_head({:file, path}) do
    case File.open(path, [:read, :binary, :raw], &IO.binread(&1, 33)) do
      {:ok, head} when is_binary(head) -> head
      _unreadable -> {:error, "can't read #{path}"}
    end
  end

  defp png_head(png) when is_binary(png), do: binary_part(png, 0, min(33, byte_size(png)))

  defp head_size(<<@signature, 13::32, "IHDR", width::32, height::32, _rest::binary>>)
       when width > 0 and height > 0,
       do: {:ok, {width, height}}

  defp head_size({:error, reason}), do: {:error, reason}
  defp head_size(_other), do: {:error, "not a PNG"}

  # A frame's width, height and compressed RGBA image data.
  defp frame_data({:file, path}) do
    case File.read(path) do
      {:ok, png} -> frame_data(png)
      {:error, reason} -> {:error, "can't read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp frame_data(<<@signature, rest::binary>> = png) do
    with {:ok, found} <- chunks(rest, %{ihdr: nil, idat: [], trns: nil}),
         do: rgba_data(found.ihdr, found.idat, png)
  end

  defp frame_data(_other), do: {:error, "not a PNG"}

  defp rgba_data(<<width::32, height::32, 8, 6, 0, 0, 0>>, idat, _png),
    do: {:ok, width, height, IO.iodata_to_binary(idat)}

  defp rgba_data(_other_format, _idat, png) do
    with {:ok, image} <- decode(png),
         do: frame_data(encode(image.pixels, image.width, image.height))
  end

  defp blank_idat(width, height) do
    row = [0, :binary.copy(<<0, 0, 0, 0>>, width)]
    :zlib.compress(List.duplicate(row, height))
  end

  @typedoc "An animation's frame: where it is drawn, for how long, and its pixels."
  @type animation_frame :: %{
          x: non_neg_integer(),
          y: non_neg_integer(),
          width: pos_integer(),
          height: pos_integer(),
          delay_ms: non_neg_integer(),
          image: image()
        }

  @doc """
  The frames of an animated PNG: its canvas `width` and `height`, how many times it
  `plays` (0: forever) and each frame's offset, size, delay and RGBA pixels (as drawn by
  itself, not composed over the frames before it).
  """
  @spec decode_animation(binary()) ::
          {:ok,
           %{
             width: pos_integer(),
             height: pos_integer(),
             plays: non_neg_integer(),
             frames: [animation_frame()]
           }}
          | {:error, String.t()}
  def decode_animation(<<@signature, rest::binary>>) do
    with {:ok, chunks} <- all_chunks(rest, []),
         {:ok, ihdr} <- fetch_chunk(chunks, "IHDR"),
         {:ok, <<_count::32, plays::32>>} <- fetch_chunk(chunks, "acTL", "not an animated PNG"),
         <<width::32, height::32, header_tail::binary-5>> <- ihdr,
         {:ok, frames} <- animation_frames(chunks, header_tail) do
      {:ok, %{width: width, height: height, plays: plays, frames: frames}}
    else
      {:error, reason} -> {:error, reason}
      _malformed -> {:error, "the PNG's animation chunks are malformed"}
    end
  end

  def decode_animation(_other), do: {:error, "not a PNG"}

  defp all_chunks(
         <<length::32, type::binary-size(4), data::binary-size(length), crc::32, rest::binary>>,
         acc
       ) do
    cond do
      :erlang.crc32([type, data]) != crc -> {:error, "the PNG's #{type} chunk is corrupt"}
      type == "IEND" -> {:ok, Enum.reverse(acc)}
      true -> all_chunks(rest, [{type, data} | acc])
    end
  end

  defp all_chunks(_rest, _acc), do: {:error, "the PNG is cut short"}

  defp fetch_chunk(chunks, type, missing \\ nil) do
    case List.keyfind(chunks, type, 0) do
      {^type, data} -> {:ok, data}
      nil -> {:error, missing || "the PNG has no #{type} chunk"}
    end
  end

  # Each fcTL starts a frame; the IDAT or fdAT chunks after it are its image data.
  defp animation_frames(chunks, header_tail) do
    chunks
    |> Enum.reduce([], fn
      {"fcTL", control}, frames ->
        [{control, []} | frames]

      {"IDAT", data}, [{control, parts} | frames] ->
        [{control, [parts | data]} | frames]

      {"fdAT", <<_seq::32, data::binary>>}, [{control, parts} | frames] ->
        [{control, [parts | data]} | frames]

      _other, frames ->
        frames
    end)
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, []}, fn {control, parts}, {:ok, frames} ->
      case animation_frame(control, parts, header_tail) do
        {:ok, frame} -> {:cont, {:ok, [frame | frames]}}
        {:error, reason} -> {:halt, {:error, "frame #{length(frames) + 1}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, frames} -> {:ok, Enum.reverse(frames)}
      error -> error
    end
  end

  defp animation_frame(
         <<_seq::32, width::32, height::32, x::32, y::32, num::16, den::16, _dispose, _blend>>,
         parts,
         header_tail
       ) do
    png =
      IO.iodata_to_binary([
        @signature,
        chunk("IHDR", <<width::32, height::32, header_tail::binary>>),
        chunk("IDAT", IO.iodata_to_binary(parts)),
        chunk("IEND", "")
      ])

    with {:ok, image} <- decode(png) do
      delay_ms = if den == 0, do: num * 10, else: div(num * 1000, den)
      {:ok, %{x: x, y: y, width: width, height: height, delay_ms: delay_ms, image: image}}
    end
  end

  defp animation_frame(_control, _parts, _header_tail), do: {:error, "malformed fcTL chunk"}

  ## Reading

  # The IHDR, tRNS and IDAT chunks' data (IDAT's gathered as iodata, in order), every
  # chunk's CRC checked.
  defp chunks(
         <<length::32, type::binary-size(4), data::binary-size(length), crc::32, rest::binary>>,
         found
       ) do
    cond do
      :erlang.crc32([type, data]) != crc -> {:error, "the PNG's #{type} chunk is corrupt"}
      type == "IHDR" -> chunks(rest, %{found | ihdr: data})
      type == "tRNS" -> chunks(rest, %{found | trns: data})
      type == "IDAT" -> chunks(rest, %{found | idat: [found.idat | data]})
      type == "IEND" and is_binary(found.ihdr) -> {:ok, found}
      type == "IEND" -> {:error, "the PNG has no IHDR chunk"}
      true -> chunks(rest, found)
    end
  end

  defp chunks(_rest, _found), do: {:error, "the PNG is cut short"}

  defp header(<<width::32, height::32, depth, color, 0, 0, interlace>>) do
    cond do
      width == 0 or height == 0 -> {:error, "the PNG is empty"}
      interlace != 0 -> {:error, "interlaced PNGs are not supported"}
      depth != 8 -> {:error, "#{depth}-bit PNGs are not supported (8-bit only)"}
      not is_map_key(@channels, color) -> {:error, "PNG color type #{color} is not supported"}
      true -> {:ok, %{width: width, height: height, color: color, bpp: @channels[color]}}
    end
  end

  defp header(_ihdr), do: {:error, "the PNG's IHDR chunk is malformed"}

  # Grayscale and RGB images may name one color transparent (16-bit fields, whatever the
  # depth); images with alpha may not.
  defp transparency(nil, _color), do: {:ok, nil}
  defp transparency(<<gray::16>>, 0), do: {:ok, gray}
  defp transparency(<<r::16, g::16, b::16>>, 2), do: {:ok, {r, g, b}}
  defp transparency(_trns, _color), do: {:error, "the PNG's tRNS chunk is malformed"}

  defp data_size(data, size) when byte_size(data) == size, do: :ok

  defp data_size(data, size) when byte_size(data) < size,
    do: {:error, "the PNG's image data is cut short"}

  defp data_size(_data, _size), do: {:error, "the PNG has more image data than its size"}

  defp inflate(idat) do
    {:ok, :zlib.uncompress(idat)}
  rescue
    ErlangError -> {:error, "the PNG's image data is corrupt"}
  end

  ## Row filters
  #
  # Bytes are added modulo 256 several at a time, as one integer (a row's, or a pixel's)
  # whose bytes can't carry into each other: the low seven bits of each are summed, then
  # the top bit is the carry xor both top bits.

  defp unfilter(data, stride, bpp, height) do
    bits = bpp * 8

    ctx = %{
      zero: :binary.copy(<<0>>, stride),
      row_bits: stride * 8,
      row_low: mask(0x7F, stride),
      row_high: mask(0x80, stride),
      bits: bits,
      low: mask(0x7F, bpp),
      high: mask(0x80, bpp),
      even: mask(0xFE, bpp)
    }

    rows(stride, data, ctx.zero, height, ctx, [])
  end

  defp mask(byte, count), do: :binary.decode_unsigned(:binary.copy(<<byte>>, count))

  defp rows(_stride, _data, _prev, 0, _ctx, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

  defp rows(_stride, <<filter, _::binary>>, _prev, _left, _ctx, acc) when filter > 4,
    do: {:error, "row #{length(acc) + 1} of the PNG has unknown filter type #{filter}"}

  defp rows(stride, data, prev, left, ctx, acc) do
    <<filter, row::binary-size(^stride), rest::binary>> = data
    line = row(filter, row, prev, ctx)
    rows(stride, rest, line, left - 1, ctx, [line | acc])
  end

  defp row(0, row, _prev, _ctx), do: row

  defp row(1, row, _prev, ctx), do: sub(ctx.bits, row, 0, ctx, <<>>)

  defp row(2, row, prev, %{zero: prev}), do: row

  defp row(2, row, prev, ctx) do
    sum =
      add(:binary.decode_unsigned(row), :binary.decode_unsigned(prev), ctx.row_low, ctx.row_high)

    <<sum::size(ctx.row_bits)>>
  end

  defp row(3, row, prev, ctx), do: average(ctx.bits, row, prev, 0, ctx, <<>>)
  defp row(4, row, prev, ctx), do: paeth(ctx.bits, row, prev, 0, 0, <<>>)

  defp add(x, y, low, high), do: bxor((x &&& low) + (y &&& low), bxor(x, y) &&& high)

  # Sub: each byte plus the one a pixel to its left.
  defp sub(_bits, <<>>, _left, _ctx, acc), do: acc

  defp sub(bits, data, left, ctx, acc) do
    <<f::size(^bits), rest::binary>> = data
    x = add(f, left, ctx.low, ctx.high)
    sub(bits, rest, x, ctx, <<acc::binary, x::size(bits)>>)
  end

  # Average: plus the floor of the mean of the left and upper bytes, which (left and up) +
  # (left xor up with each low bit cleared) / 2 gives bytewise.
  defp average(_bits, <<>>, _ups, _left, _ctx, acc), do: acc

  defp average(bits, data, ups, left, ctx, acc) do
    <<f::size(^bits), rest::binary>> = data
    <<up::size(^bits), ups::binary>> = ups
    mean = (left &&& up) + ((bxor(left, up) &&& ctx.even) >>> 1)
    x = add(f, mean, ctx.low, ctx.high)
    average(bits, rest, ups, x, ctx, <<acc::binary, x::size(bits)>>)
  end

  # Paeth: plus whichever of left, up and upper-left is closest to left + up - upper-left.
  defp paeth(_bits, <<>>, _ups, _left, _corner, acc), do: acc

  defp paeth(bits, data, ups, left, corner, acc) do
    <<f::size(^bits), rest::binary>> = data
    <<up::size(^bits), ups::binary>> = ups
    x = paeth_pixel(f, left, up, corner, bits - 8, 0)
    paeth(bits, rest, ups, x, up, <<acc::binary, x::size(bits)>>)
  end

  defp paeth_pixel(_f, _a, _b, _c, shift, acc) when shift < 0, do: acc

  defp paeth_pixel(f, a, b, c, shift, acc) do
    byte =
      (f >>> shift) + predictor(a >>> shift &&& 255, b >>> shift &&& 255, c >>> shift &&& 255)

    paeth_pixel(f, a, b, c, shift - 8, acc <<< 8 ||| (byte &&& 255))
  end

  defp predictor(a, b, c) do
    pa = abs(b - c)
    pb = abs(a - c)
    pc = abs(a + b - 2 * c)

    cond do
      pa <= pb and pa <= pc -> a
      pb <= pc -> b
      true -> c
    end
  end

  # `key`: the color tRNS makes transparent, if any.
  defp rgba(raw, 6, nil), do: raw
  defp rgba(raw, 4, nil), do: for(<<v, a <- raw>>, into: <<>>, do: <<v, v, v, a>>)
  defp rgba(raw, 2, nil), do: for(<<r, g, b <- raw>>, into: <<>>, do: <<r, g, b, 255>>)
  defp rgba(raw, 0, nil), do: for(<<v <- raw>>, into: <<>>, do: <<v, v, v, 255>>)

  defp rgba(raw, 2, {kr, kg, kb}) do
    for <<r, g, b <- raw>>, into: <<>> do
      <<r, g, b, if(r == kr and g == kg and b == kb, do: 0, else: 255)>>
    end
  end

  defp rgba(raw, 0, key),
    do: for(<<v <- raw>>, into: <<>>, do: <<v, v, v, if(v == key, do: 0, else: 255)>>)
end
