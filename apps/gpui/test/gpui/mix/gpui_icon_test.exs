defmodule Mix.Tasks.Gpui.IconTest do
  # Changes the working directory, which is the whole VM's.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    project = Path.join(tmp_dir, "app")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "mix.exs"), "")
    on_exit(fn -> Mix.shell(shell) end)
    %{project: project}
  end

  defp png!(dir, name, width, height) do
    path = Path.join(dir, name)
    pixels = :binary.copy(<<20, 120, 200, 255>>, width * height)
    File.write!(path, GPUI.Inspector.PNG.encode(pixels, width, height))
    path
  end

  defp icon(project, args), do: File.cd!(project, fn -> Mix.Tasks.Gpui.Icon.run(args) end)

  test "installs a square source as priv/branding/icon.png", %{tmp_dir: tmp, project: project} do
    source = png!(tmp, "master.png", 1024, 1024)

    icon(project, ["--source", source])

    assert File.read!(Path.join(project, "priv/branding/icon.png")) == File.read!(source)
    assert_received {:mix_shell, :info, ["Installing icon from " <> _]}
    assert_received {:mix_shell, :info, ["Icon written to priv/branding/icon.png (1024×1024)"]}
    refute_received {:mix_shell, :info, ["\e[33mWarning" <> _]}
  end

  test "installs a source smaller than 1024 pixels with a warning",
       %{tmp_dir: tmp, project: project} do
    source = png!(tmp, "small.png", 512, 512)

    icon(project, ["--source", source])

    assert File.exists?(Path.join(project, "priv/branding/icon.png"))
    assert_received {:mix_shell, :info, ["\e[33mWarning: " <> warning]}
    assert warning =~ "is 512×512; 1024×1024 is recommended"
  end

  test "refuses a source that isn't a PNG", %{tmp_dir: tmp, project: project} do
    source = Path.join(tmp, "icon.png")
    File.write!(source, "not an image")

    assert_raise Mix.Error, ~r/is not a PNG/, fn -> icon(project, ["--source", source]) end
    refute File.exists?(Path.join(project, "priv/branding/icon.png"))
  end

  defp chunk(type, data),
    do: <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>

  # A 256×256 RGBA PNG whose IDAT chunk holds `image_data` (CRCs correct).
  defp png_with_image_data(image_data) do
    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<256::32, 256::32, 8, 6, 0, 0, 0>>) <>
      chunk("IDAT", image_data) <> chunk("IEND", "")
  end

  defp refused!(project, tmp, bytes, message) do
    installed = Path.join(project, "priv/branding/icon.png")
    icon(project, ["--source", png!(tmp, "good.png", 1024, 1024)])
    good = File.read!(installed)
    source = Path.join(tmp, "bad.png")
    File.write!(source, bytes)

    assert_raise Mix.Error, message, fn -> icon(project, ["--source", source]) end
    assert File.read!(installed) == good
  end

  test "refuses a file that is only a PNG header, keeping the installed icon",
       %{tmp_dir: tmp, project: project} do
    header = <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", 1024::32, 1024::32>>

    refused!(project, tmp, header, ~r/bad.png is truncated/)
  end

  test "refuses a PNG cut off before its end", %{tmp_dir: tmp, project: project} do
    whole = File.read!(png!(tmp, "whole.png", 512, 512))
    cut = binary_part(whole, 0, byte_size(whole) - 12)

    refused!(project, tmp, cut, ~r/bad.png is truncated/)
  end

  test "refuses a PNG whose image data is corrupt", %{tmp_dir: tmp, project: project} do
    whole = File.read!(png!(tmp, "whole.png", 512, 512))
    {at, 4} = :binary.match(whole, "IDAT")
    offset = at + 10
    <<before::binary-size(^offset), byte, rest::binary>> = whole
    flipped = <<before::binary, Bitwise.bxor(byte, 0xFF), rest::binary>>

    refused!(project, tmp, flipped, ~r/its IDAT chunk fails its checksum/)
  end

  test "refuses image data that doesn't decompress, or doesn't fill the image",
       %{tmp_dir: tmp, project: project} do
    refused!(
      project,
      tmp,
      png_with_image_data("not deflate data"),
      ~r/its image data doesn't decompress/
    )

    half = :zlib.compress(:binary.copy(<<0>> <> :binary.copy(<<1, 2, 3, 255>>, 256), 128))

    refused!(project, tmp, png_with_image_data(half), ~r/doesn't match its size/)
  end

  test "refuses a source that isn't square", %{tmp_dir: tmp, project: project} do
    source = png!(tmp, "wide.png", 512, 256)

    assert_raise Mix.Error, ~r/must be square; it is 512×256/, fn ->
      icon(project, ["--source", source])
    end
  end

  test "refuses a source smaller than 256 pixels", %{tmp_dir: tmp, project: project} do
    source = png!(tmp, "tiny.png", 128, 128)

    assert_raise Mix.Error, ~r/at least 256×256/, fn -> icon(project, ["--source", source]) end
  end

  test "refuses a source that doesn't exist", %{project: project} do
    assert_raise Mix.Error, ~r/Source file not found/, fn ->
      icon(project, ["--source", "missing.png"])
    end
  end

  test "runs only from a project root", %{tmp_dir: tmp} do
    source = png!(tmp, "master.png", 1024, 1024)
    outside = Path.join(tmp, "elsewhere")
    File.mkdir_p!(outside)

    assert_raise Mix.Error, ~r/No mix.exs found/, fn -> icon(outside, ["--source", source]) end
  end

  test "without a source checks the installed icon", %{tmp_dir: tmp, project: project} do
    assert_raise Mix.Error, ~r/No icon at priv\/branding\/icon.png/, fn -> icon(project, []) end

    icon(project, ["--source", png!(tmp, "master.png", 1024, 1024)])
    icon(project, [])

    assert_received {:mix_shell, :info, ["Icon OK: priv/branding/icon.png (1024×1024)"]}
  end
end
