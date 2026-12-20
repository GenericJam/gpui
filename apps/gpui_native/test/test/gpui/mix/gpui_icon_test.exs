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
  defp installed_small(project), do: Path.join(project, "priv/branding/icon-small.png")

  defp solid_png(dir, name, size, {r, g, b, a}) do
    pixels = :binary.copy(<<r, g, b, a>>, size * size)
    write!(dir, name, GPUI.Inspector.PNG.encode(pixels, size, size))
  end

  defp dib_pixel(
         <<40::little-32, _w::little-32, _h::little-32, _::binary-size(28), b, g, r, a,
           _::binary>>
       ),
       do: {r, g, b, a}

  defp png_center_pixel(bytes) do
    image =
      case bytes do
        <<137, "PNG", _::binary>> -> bytes
      end

    {:ok, w, h, rgba} = GPUI.Native.Backend.decode_image(image)
    offset = (div(h, 2) * w + div(w, 2)) * 4
    <<r, g, b, a>> = binary_part(rgba, offset, 4)
    {r, g, b, a}
  end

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

  defp master(tmp), do: write!(tmp, "master.png", png(1024, 8, 6, 0, nil, rows(1024, 0, 4096)))

  @hicolor [16, 32, 48, 64, 128, 256, 512]

  # The `.ico`'s entries as {width, height, planes, bits per pixel, data}.
  defp ico_entries(
         <<0::little-16, 1::little-16, count::little-16, entries::binary-size(count * 16),
           _data::binary>> = ico
       ) do
    for <<width, height, 0, 0, planes::little-16, bits::little-16, length::little-32,
          offset::little-32 <- entries>> do
      assert offset + length <= byte_size(ico)
      {width, height, planes, bits, binary_part(ico, offset, length)}
    end
  end

  # The `.icns`'s entries as {type, PNG width, PNG height}.
  defp icns_entries(<<"icns", length::32, chunks::binary>> = icns) do
    assert length == byte_size(icns)
    chunks(chunks)
  end

  defp chunks(<<>>), do: []

  defp chunks(<<type::binary-4, length::32, png::binary-size(length - 8), rest::binary>>) do
    <<137, "PNG", _::binary-4, _::32, "IHDR", width::32, height::32, _::binary>> = png
    [{type, width, height} | chunks(rest)]
  end

  test "--platforms writes the packaging icons made from the master",
       %{tmp_dir: tmp, project: project} do
    icon(project, ["--source", master(tmp), "--platforms", "--name", "com.example.icons"])
    generated = Path.join(project, "priv/branding/generated")

    entries = ico_entries(File.read!(Path.join(generated, "icon.ico")))

    assert for({width, height, planes, bits, _data} <- entries, do: {width, height, planes, bits}) ==
             for(size <- [16, 24, 32, 48, 64, 0], do: {size, size, 1, 32})

    {_width, _height, _planes, _bits, large} = List.last(entries)
    assert <<137, "PNG", _::binary>> = large

    for {width, _height, _planes, _bits, bitmap} <- Enum.drop(entries, -1) do
      assert <<40::little-32, ^width::little-32, height::little-32, _::binary>> = bitmap
      assert height == 2 * width
    end

    assert icns_entries(File.read!(Path.join(generated, "icon.icns"))) == [
             {"icp4", 16, 16},
             {"icp5", 32, 32},
             {"ic11", 32, 32},
             {"icp6", 64, 64},
             {"ic12", 64, 64},
             {"ic07", 128, 128},
             {"ic08", 256, 256},
             {"ic13", 256, 256},
             {"ic09", 512, 512},
             {"ic14", 512, 512},
             {"ic10", 1024, 1024}
           ]

    # Each Linux icon is one the app's own decoder reads at its size.
    for size <- @hicolor do
      path = Path.join(generated, "hicolor/#{size}x#{size}/apps/com.example.icons.png")
      assert GPUI.Native.Backend.check_app_icon(path) == {:ok, {size, size}}
    end

    assert File.ls!(Path.join(generated, "hicolor")) |> Enum.sort() ==
             Enum.sort(for size <- @hicolor, do: "#{size}x#{size}")

    assert_received {:mix_shell, :info, ["Packaging icons written to priv/branding/generated"]}

    assert_received {:mix_shell, :info,
                     ["  Windows: priv/branding/generated/icon.ico (16, 24, 32, 48, 64, 256 px)"]}

    assert_received {:mix_shell, :info,
                     [
                       "  macOS:   priv/branding/generated/icon.icns (16, 32, 64, 128, 256, 512, 1024 px)"
                     ]}

    assert_received {:mix_shell, :info,
                     [
                       "  Linux:   priv/branding/generated/hicolor/<N>x<N>/apps/com.example.icons.png (16, 32, 48, 64, 128, 256, 512 px)"
                     ]}
  end

  test "--out writes the packaging icons from the installed master elsewhere",
       %{tmp_dir: tmp, project: project} do
    icon(project, ["--source", master(tmp)])
    icon(project, ["--platforms", "--out", "dist/icons", "--name", "my-app"])

    dist = Path.join(project, "dist/icons")
    assert File.regular?(Path.join(dist, "icon.ico"))
    assert File.regular?(Path.join(dist, "icon.icns"))
    assert File.regular?(Path.join(dist, "hicolor/512x512/apps/my-app.png"))
    refute File.exists?(Path.join(project, "priv/branding/generated"))
    assert_received {:mix_shell, :info, ["Icon OK: priv/branding/icon.png (1024×1024)"]}
  end

  test "a refused master writes no packaging icons", %{tmp_dir: tmp, project: project} do
    good = File.read!(master(tmp))
    icon(project, ["--source", Path.join(tmp, "master.png")])

    for {kind, bytes} <- [
          {"not a PNG", "not an image"},
          {"too small", png(128, 8, 6, 0, nil, rows(128, 0, 512))}
        ] do
      source = write!(tmp, "bad.png", bytes)

      assert_raise Mix.Error, fn ->
        icon(project, ["--source", source, "--platforms", "--name", "my-app"])
      end

      refute File.exists?(Path.join(project, "priv/branding/generated")), kind
      assert File.read!(installed(project)) == good, kind
    end
  end

  test "--platforms without an identity or --name changes nothing",
       %{tmp_dir: tmp, project: project} do
    assert_raise Mix.Error, ~r/has no GPUI.Application with an identity\/0. Pass --name ID/, fn ->
      icon(project, ["--source", master(tmp), "--platforms"])
    end

    assert_raise Mix.Error, ~r/--name \.\.\/up isn't an icon name/, fn ->
      icon(project, ["--source", master(tmp), "--platforms", "--name", "../up"])
    end

    # 252 + ".png" is over the 255 bytes a file name can have.
    long = String.duplicate("a", 252)

    assert_raise Mix.Error, ~r/--name a+ is too long for an icon name: .*at most 251/, fn ->
      icon(project, ["--source", master(tmp), "--platforms", "--name", long])
    end

    assert_raise Mix.Error, ~r/add --platforms/, fn ->
      icon(project, ["--source", master(tmp), "--name", "my-app"])
    end

    assert File.ls!(project) == ["mix.exs"]
  end

  # A project of its own (its build in its own _build), with a GPUI.Application whose
  # identity id is `id`, that keeps GPUI on the code path while it compiles. Runs
  # `mix gpui.icon` in it with `args`.
  defp icon_in_identity_project(tmp, app, id, args) do
    project = Path.join(tmp, Atom.to_string(app))
    module = Macro.camelize(Atom.to_string(app))
    File.mkdir_p!(Path.join(project, "lib"))

    File.write!(Path.join(project, "mix.exs"), """
    defmodule #{module}.MixProject do
      use Mix.Project
      def project, do: [app: :#{app}, version: "0.1.0", prune_code_paths: false]
    end
    """)

    File.write!(Path.join(project, "lib/app.ex"), """
    defmodule #{module} do
      use GPUI.Application
      @impl GPUI.Application
      def mount(_session), do: {:ok, []}
      @impl GPUI.Application
      def identity, do: GPUI.Application.Identity.new!(id: "#{id}", name: "Identity App")
    end
    """)

    on_exit(fn ->
      Application.unload(app)
      Code.delete_path(Path.join(project, "_build/test/lib/#{app}/ebin"))
    end)

    Mix.Project.in_project(app, project, fn _module ->
      # Under `mix test` from the umbrella root, Mix runs a non-recursive task such as
      # `compile` at the root, where it has already run, so the task's own
      # `Mix.Task.run("compile")` wouldn't build this project: build it here.
      Mix.Tasks.Compile.run([])
      Mix.Tasks.Gpui.Icon.run(args)
    end)

    project
  end

  test "--platforms names the Linux icons after the application's identity",
       %{tmp_dir: tmp} do
    project =
      icon_in_identity_project(tmp, :icon_identity_app, "com.example.identity-app", [
        "--source",
        master(tmp),
        "--platforms"
      ])

    for size <- @hicolor do
      assert File.regular?(
               Path.join(
                 project,
                 "priv/branding/generated/hicolor/#{size}x#{size}/apps/com.example.identity-app.png"
               )
             )
    end
  end

  test "an identity id too long for an icon file name writes nothing", %{tmp_dir: tmp} do
    # A valid identity id (at most 255 bytes) whose `.png` file name would be 256 bytes.
    id = "com." <> String.duplicate("a", 248)

    assert_raise Mix.Error, ~r/the identity id com\.a+ is too long for an icon name/, fn ->
      icon_in_identity_project(tmp, :icon_long_identity_app, id, [
        "--source",
        master(tmp),
        "--platforms"
      ])
    end

    refute File.exists?(Path.join([tmp, "icon_long_identity_app", "priv"]))
  end

  test "--small-source validates, installs, and is checked when present",
       %{tmp_dir: tmp, project: project} do
    wide = solid_png(tmp, "wide-small.png", 64, {0, 0, 255, 255})

    File.write!(
      wide,
      GPUI.Inspector.PNG.encode(:binary.copy(<<0, 0, 255, 255>>, 64 * 32), 64, 32)
    )

    tiny = solid_png(tmp, "tiny-small.png", 16, {0, 0, 255, 255})
    bad = write!(tmp, "bad-small.png", "not a png")
    small32 = solid_png(tmp, "small32.png", 32, {20, 40, 220, 255})
    small64 = solid_png(tmp, "small64.png", 64, {20, 40, 220, 255})

    assert_raise Mix.Error, ~r/must be square; it is 64×32/, fn ->
      icon(project, ["--small-source", wide])
    end

    assert_raise Mix.Error, ~r/is 16×16; a small icon must be at least 32×32/, fn ->
      icon(project, ["--small-source", tiny])
    end

    assert_raise Mix.Error, ~r/bad-small\.png isn't a PNG GPUI can show/, fn ->
      icon(project, ["--small-source", bad])
    end

    refute File.exists?(installed_small(project))

    # Works without requiring a master yet.
    icon(project, ["--small-source", small32])
    assert File.read!(installed_small(project)) == File.read!(small32)

    assert_received {:mix_shell, :info,
                     ["Small icon written to priv/branding/icon-small.png (32×32)"]}

    # Invalid replacement keeps the existing small icon.
    assert_raise Mix.Error, ~r/at least 32×32/, fn ->
      icon(project, ["--small-source", tiny])
    end

    assert File.read!(installed_small(project)) == File.read!(small32)

    # Paired with an invalid small icon, a valid --source does not overwrite the master.
    red = solid_png(tmp, "red.png", 256, {220, 20, 20, 255})

    assert_raise Mix.Error, ~r/at least 32×32/, fn ->
      icon(project, ["--source", red, "--small-source", tiny])
    end

    refute File.exists?(installed(project))

    # Check mode reports both master and small icon when present.
    icon(project, ["--source", red, "--small-source", small64])
    assert File.read!(installed_small(project)) == File.read!(small64)
    icon(project, [])
    assert_received {:mix_shell, :info, ["Icon OK: priv/branding/icon.png (256×256)"]}

    assert_received {:mix_shell, :info, ["Small icon OK: priv/branding/icon-small.png (64×64)"]}
  end

  test "installing a master preserves the old master selected as small artwork",
       %{tmp_dir: tmp, project: project} do
    old_master = solid_png(tmp, "blue-master.png", 256, {20, 40, 220, 255})
    new_master = solid_png(tmp, "red-master.png", 256, {220, 20, 20, 255})
    icon(project, ["--source", old_master])

    icon(project, ["--source", new_master, "--small-source", installed(project)])

    assert File.read!(installed(project)) == File.read!(new_master)
    assert File.read!(installed_small(project)) == File.read!(old_master)
  end

  test "--platforms uses the small icon for sizes <= 32 px and the master above 32 px",
       %{tmp_dir: tmp, project: project} do
    red = {220, 20, 20, 255}
    blue = {20, 40, 220, 255}
    red_master = solid_png(tmp, "red-master.png", 256, red)
    blue_small = solid_png(tmp, "blue-small.png", 64, blue)

    icon(project, [
      "--source",
      red_master,
      "--small-source",
      blue_small,
      "--platforms",
      "--name",
      "com.example.split"
    ])

    generated = Path.join(project, "priv/branding/generated")

    # Windows `.ico`: 16, 24, 32 from small (blue); 48, 64, 256 from master (red).
    for {width, _h, _planes, _bits, data} <-
          ico_entries(File.read!(Path.join(generated, "icon.ico"))) do
      case width do
        0 -> assert png_center_pixel(data) == red
        size when size <= 32 -> assert dib_pixel(data) == blue
        _size -> assert dib_pixel(data) == red
      end
    end

    # macOS `.icns`: icp4 (16), icp5 (32), ic11 (32) from small (blue); 64+ from master (red).
    <<"icns", _len::32, chunks::binary>> = File.read!(Path.join(generated, "icon.icns"))

    for {type, size, png_bytes} <- chunks_with_bytes(chunks) do
      expected = if size <= 32, do: blue, else: red
      assert png_center_pixel(png_bytes) == expected, "icns #{type} (#{size})"
    end

    # Linux hicolor: 16, 32 from small (blue); 48..512 from master (red).
    for size <- @hicolor do
      path = Path.join(generated, "hicolor/#{size}x#{size}/apps/com.example.split.png")
      expected = if size <= 32, do: blue, else: red
      assert png_center_pixel(File.read!(path)) == expected, "hicolor #{size}"
    end

    assert_received {:mix_shell, :info,
                     ["  Small:   priv/branding/icon-small.png (sizes ≤ 32 px)"]}
  end

  test "--platforms without icon-small.png produces output identical to master-only",
       %{tmp_dir: tmp, project: project} do
    red = {220, 20, 20, 255}
    red_master = solid_png(tmp, "red-only.png", 256, red)

    icon(project, ["--source", red_master, "--platforms", "--name", "com.example.same"])
    generated = Path.join(project, "priv/branding/generated")

    refute_received {:mix_shell, :info, ["  Small:" <> _]}

    for {width, _h, _planes, _bits, data} <-
          ico_entries(File.read!(Path.join(generated, "icon.ico"))) do
      if width == 0,
        do: assert(png_center_pixel(data) == red),
        else: assert(dib_pixel(data) == red)
    end

    for size <- @hicolor do
      path = Path.join(generated, "hicolor/#{size}x#{size}/apps/com.example.same.png")
      assert png_center_pixel(File.read!(path)) == red, "hicolor #{size}"
    end
  end

  defp chunks_with_bytes(<<>>), do: []

  defp chunks_with_bytes(
         <<type::binary-4, length::32, png::binary-size(length - 8), rest::binary>>
       ) do
    <<137, "PNG", _::binary-4, _::32, "IHDR", width::32, _height::32, _::binary>> = png
    [{type, width, png} | chunks_with_bytes(rest)]
  end
end
