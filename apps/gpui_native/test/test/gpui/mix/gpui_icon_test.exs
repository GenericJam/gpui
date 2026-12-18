defmodule GPUI.Native.IconTaskTest do
  # `mix gpui.icon` with the native decoder the running app uses. Changes the working
  # directory, which is the whole VM's.
  use ExUnit.Case, async: false

  @moduletag :native
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
    project = Path.join(tmp_dir, "app")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "mix.exs"), "")
    %{project: project}
  end

  defp icon(project, args), do: File.cd!(project, fn -> Mix.Tasks.Gpui.Icon.run(args) end)
  defp installed(project), do: Path.join(project, "priv/branding/icon.png")

  defp chunk(type, data),
    do: <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>

  # A PNG as the format lays it out (every CRC correct): `size`×`size`, IHDR's depth,
  # color type and interlace method, an optional palette, and `rows` (filtered scanlines)
  # compressed as the image data.
  defp png(size, depth, color, interlace, palette, rows) do
    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<size::32, size::32, depth, color, 0, 0, interlace>>) <>
      if(palette, do: chunk("PLTE", palette), else: "") <>
      chunk("IDAT", :zlib.compress(rows)) <> chunk("IEND", "")
  end

  # `size` scanlines of `bytes` pixel bytes, each after `filter`.
  defp rows(size, filter, bytes),
    do: :binary.copy(<<filter>> <> :binary.copy(<<0x40>>, bytes), size)

  defp write!(dir, name, bytes) do
    path = Path.join(dir, name)
    File.write!(path, bytes)
    path
  end

  test "installs the PNG kinds icons come in", %{tmp_dir: tmp, project: project} do
    accepted = [
      {"rgba8.png", png(1024, 8, 6, 0, nil, rows(1024, 0, 1024 * 4))},
      {"rgba16.png", png(256, 16, 6, 0, nil, rows(256, 0, 256 * 8))},
      {"indexed.png", png(256, 8, 3, 0, <<0, 128, 96, 255, 255, 255>>, rows(256, 0, 256))},
      {"gray_alpha.png", png(256, 8, 4, 0, nil, rows(256, 0, 256 * 2))}
    ]

    for {name, bytes} <- accepted do
      source = write!(tmp, name, bytes)
      icon(project, ["--source", source])
      assert File.read!(installed(project)) == bytes, name
    end

    assert_received {:mix_shell, :info, ["Icon written to priv/branding/icon.png (1024×1024)"]}
    assert_received {:mix_shell, :info, ["Icon written to priv/branding/icon.png (256×256)"]}
  end

  test "refuses a PNG the app couldn't show, keeping the installed icon",
       %{tmp_dir: tmp, project: project} do
    good = File.read!(write!(tmp, "good.png", png(1024, 8, 6, 0, nil, rows(1024, 0, 4096))))
    icon(project, ["--source", Path.join(tmp, "good.png")])

    refused = [
      {"interlaced without image data", png(256, 8, 6, 1, nil, "")},
      {"bit depth 0", png(256, 0, 6, 0, nil, rows(256, 0, 1024))},
      {"unknown row filter", png(256, 8, 6, 0, nil, rows(256, 7, 1024))},
      {"indexed without a palette", png(256, 8, 3, 0, nil, rows(256, 0, 256))},
      {"only a header", <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", 1024::32, 1024::32>>},
      {"not a PNG", "not an image"}
    ]

    for {kind, bytes} <- refused do
      source = write!(tmp, "bad.png", bytes)

      error =
        assert_raise Mix.Error, fn -> icon(project, ["--source", source]) end

      assert error.message =~ "bad.png isn't a PNG GPUI can show: ", kind
      assert File.read!(installed(project)) == good, kind
    end
  end

  test "checks the size the decoder reads", %{tmp_dir: tmp, project: project} do
    wide =
      write!(
        tmp,
        "wide.png",
        GPUI.Inspector.PNG.encode(:binary.copy(<<0, 0, 0, 255>>, 512 * 256), 512, 256)
      )

    tiny =
      write!(
        tmp,
        "tiny.png",
        GPUI.Inspector.PNG.encode(:binary.copy(<<0, 0, 0, 255>>, 128 * 128), 128, 128)
      )

    small =
      write!(
        tmp,
        "small.png",
        GPUI.Inspector.PNG.encode(:binary.copy(<<0, 0, 0, 255>>, 512 * 512), 512, 512)
      )

    assert_raise Mix.Error, ~r/must be square; it is 512×256/, fn ->
      icon(project, ["--source", wide])
    end

    assert_raise Mix.Error, ~r/at least 256×256/, fn -> icon(project, ["--source", tiny]) end

    icon(project, ["--source", small])
    assert File.read!(installed(project)) == File.read!(small)
    assert_received {:mix_shell, :info, ["\e[33mWarning: " <> warning]}
    assert warning =~ "is 512×512; 1024×1024 is recommended"
  end

  test "without a source checks the installed icon", %{tmp_dir: tmp, project: project} do
    icon(project, [
      "--source",
      write!(tmp, "master.png", png(1024, 8, 6, 0, nil, rows(1024, 0, 4096)))
    ])

    icon(project, [])

    assert_received {:mix_shell, :info, ["Icon OK: priv/branding/icon.png (1024×1024)"]}
  end
end
