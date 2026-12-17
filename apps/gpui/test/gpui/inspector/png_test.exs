defmodule GPUI.Inspector.PNGTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias GPUI.Inspector.PNG

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  # A window capture written by the native renderer (the `image` crate's encoder picks a
  # filter per row: this one has Sub, Up, Average and Paeth rows), and the sha256 of its
  # RGBA pixels as the `image` crate decodes them.
  @capture Path.expand("../../fixtures/capture.png", __DIR__)
  @capture_pixels_sha256 "EC5C7841271A6848DD7FE8EDE1B7716B9D981EBBBBD853511F4D641D6A4CCA5F"

  test "an encoded image decodes to the same pixels" do
    pixels = noise(37 * 21 * 4, 1)
    png = PNG.encode(pixels, 37, 21)
    assert <<@signature, _::binary>> = png
    assert {:ok, %{width: 37, height: 21, pixels: ^pixels}} = PNG.decode(png)
  end

  # Every filter type, alone and mixed row by row, for every 8-bit color type: rows of
  # noise make each filter's arithmetic wrap around and every Paeth branch get taken.
  for {color, bpp} <- [{6, 4}, {2, 3}, {4, 2}, {0, 1}] do
    test "every row filter decodes, color type #{color}" do
      {width, height} = {23, 9}
      raw = noise(width * height * unquote(bpp), unquote(color))

      for filters <- [[0], [1], [2], [3], [4], [4, 3, 2, 1, 0, 3, 4, 1, 2]] do
        png = filtered_png(raw, width, height, unquote(color), filters)
        assert {:ok, %{width: ^width, height: ^height, pixels: pixels}} = PNG.decode(png)
        assert pixels == rgba(raw, unquote(color)), "filters #{inspect(filters)}"
      end
    end
  end

  test "a capture from the native renderer decodes as the image crate decodes it" do
    png = File.read!(@capture)
    assert %{width: width, height: height, pixels: pixels} = PNG.decode!(png)
    assert byte_size(pixels) == width * height * 4
    assert Base.encode16(:crypto.hash(:sha256, pixels)) == @capture_pixels_sha256
    assert %{pixels: ^pixels} = PNG.decode!(PNG.encode(pixels, width, height))
  end

  test "images it can't read are refused with the reason" do
    header = fn depth, color, interlace ->
      png_of([{"IHDR", <<2::32, 2::32, depth, color, 0, 0, interlace>>}, {"IEND", ""}])
    end

    assert {:error, "not a PNG"} = PNG.decode("GIF89a")
    assert {:error, "16-bit" <> _} = PNG.decode(header.(16, 6, 0))
    assert {:error, "PNG color type 3" <> _} = PNG.decode(header.(8, 3, 0))
    assert {:error, "interlaced" <> _} = PNG.decode(header.(8, 6, 1))

    png = PNG.encode(noise(16, 2), 2, 2)
    assert {:error, "the PNG is cut short"} = PNG.decode(binary_part(png, 0, byte_size(png) - 20))
    assert {:error, "the PNG's image data is cut short"} = PNG.decode(truncated_data())
    assert_raise ArgumentError, "not a PNG", fn -> PNG.decode!("") end
  end

  test "a grayscale or RGB image's transparent color (tRNS) decodes transparent" do
    gray = <<10, 20, 10, 30>>

    png =
      png_of([
        {"IHDR", <<2::32, 2::32, 8, 0, 0, 0, 0>>},
        {"tRNS", <<10::16>>},
        {"IDAT", :zlib.compress([0, binary_part(gray, 0, 2), 0, binary_part(gray, 2, 2)])},
        {"IEND", ""}
      ])

    assert {:ok, %{pixels: <<10, 10, 10, 0, 20, 20, 20, 255, 10, 10, 10, 0, 30, 30, 30, 255>>}} =
             PNG.decode(png)

    rgb = <<1, 2, 3, 1, 2, 4>>

    png =
      png_of([
        {"IHDR", <<2::32, 1::32, 8, 2, 0, 0, 0>>},
        {"tRNS", <<1::16, 2::16, 3::16>>},
        {"IDAT", :zlib.compress([0, rgb])},
        {"IEND", ""}
      ])

    assert {:ok, %{pixels: <<1, 2, 3, 0, 1, 2, 4, 255>>}} = PNG.decode(png)
  end

  test "damaged images are refused, not misread" do
    png = PNG.encode(noise(16, 3), 2, 2)

    # A flipped bit in the image data: its CRC no longer matches.
    <<head::binary-size(45), byte, tail::binary>> = png

    assert {:error, "the PNG's IDAT chunk is corrupt"} =
             PNG.decode(<<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)

    rows = [0, noise(8, 4), 0, noise(8, 5)]

    image = fn data ->
      png_of([
        {"IHDR", <<2::32, 2::32, 8, 6, 0, 0, 0>>},
        {"IDAT", :zlib.compress(data)},
        {"IEND", ""}
      ])
    end

    assert {:ok, _} = PNG.decode(image.(rows))
    assert {:error, "the PNG has more image data than its size"} = PNG.decode(image.([rows, 0]))

    assert {:error, "row 2 of the PNG has unknown filter type 5"} =
             PNG.decode(image.(List.replace_at(rows, 2, 5)))

    assert_raise ArgumentError, ~r/unknown filter type 5/, fn ->
      PNG.decode!(image.(List.replace_at(rows, 2, 5)))
    end
  end

  defp truncated_data,
    do:
      png_of([
        {"IHDR", <<4::32, 4::32, 8, 6, 0, 0, 0>>},
        {"IDAT", :zlib.compress(<<0, 1, 2, 3>>)},
        {"IEND", ""}
      ])

  # Deterministic bytes that change from one to the next.
  defp noise(size, seed) do
    {bytes, _} =
      Enum.map_reduce(1..size, seed * 7919 + 17, fn _, state ->
        state = rem(state * 1_103_515_245 + 12_345, 2_147_483_648)
        {state >>> 16 &&& 255, state}
      end)

    :binary.list_to_bin(bytes)
  end

  defp rgba(raw, 6), do: raw
  defp rgba(raw, 2), do: for(<<r, g, b <- raw>>, into: <<>>, do: <<r, g, b, 255>>)
  defp rgba(raw, 4), do: for(<<v, a <- raw>>, into: <<>>, do: <<v, v, v, a>>)
  defp rgba(raw, 0), do: for(<<v <- raw>>, into: <<>>, do: <<v, v, v, 255>>)

  # A PNG of `raw` (in `color`'s layout), row i filtered with filter i mod length(filters),
  # filtering as the PNG specification defines it.
  defp filtered_png(raw, width, height, color, filters) do
    bpp = %{0 => 1, 2 => 3, 4 => 2, 6 => 4}[color]
    stride = width * bpp
    rows = for <<row::binary-size(^stride) <- raw>>, do: :binary.bin_to_list(row)

    {data, _prev} =
      rows
      |> Enum.with_index()
      |> Enum.map_reduce(List.duplicate(0, stride), fn {row, index}, prev ->
        filter = Enum.at(filters, rem(index, length(filters)))
        {[filter | filter(filter, row, prev, bpp)], row}
      end)

    png_of([
      {"IHDR", <<width::32, height::32, 8, color, 0, 0, 0>>},
      {"IDAT", :zlib.compress(data)},
      {"IEND", ""}
    ])
  end

  defp filter(0, row, _prev, _bpp), do: row

  defp filter(type, row, prev, bpp) do
    left = List.duplicate(0, bpp) ++ row
    corner = List.duplicate(0, bpp) ++ prev

    Enum.zip_with([row, left, prev, corner], fn [x, a, b, c] ->
      x - predict(type, a, b, c) &&& 255
    end)
  end

  defp predict(1, a, _b, _c), do: a
  defp predict(2, _a, b, _c), do: b
  defp predict(3, a, b, _c), do: div(a + b, 2)

  defp predict(4, a, b, c) do
    p = a + b - c
    {pa, pb, pc} = {abs(p - a), abs(p - b), abs(p - c)}

    cond do
      pa <= pb and pa <= pc -> a
      pb <= pc -> b
      true -> c
    end
  end

  defp png_of(chunks) do
    IO.iodata_to_binary([
      @signature
      | for {type, data} <- chunks do
          [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
        end
    ])
  end
end
