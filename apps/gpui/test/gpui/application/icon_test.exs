defmodule GPUI.Application.IconTest do
  use ExUnit.Case, async: true

  alias GPUI.Application.Icon

  @moduletag :tmp_dir

  # A loaded OTP application at `<tmp>/<app>` owning `module`, as a GPUI application's
  # module is owned by its project's application.
  defp application(%{tmp_dir: tmp_dir}) do
    id = System.unique_integer([:positive])
    app = :"gpui_icon_fixture_#{id}"
    module = Module.concat(GPUI.IconFixture, "App#{id}")
    dir = Path.join(tmp_dir, Atom.to_string(app))
    ebin = Path.join(dir, "ebin")
    File.mkdir_p!(ebin)
    Code.prepend_path(ebin)

    :ok =
      :application.load(
        {:application, app,
         [description: ~c"icon fixture", vsn: ~c"0.1.0", modules: [module], registered: []]}
      )

    on_exit(fn ->
      :application.unload(app)
      Code.delete_path(ebin)
    end)

    {module, dir}
  end

  defp write!(dir, relative) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, GPUI.Inspector.PNG.encode(<<0, 0, 0, 255>>, 1, 1))
    path
  end

  defp expanded({:ok, paths}), do: {:ok, Enum.map(paths, &Path.expand/1)}
  defp expanded(other), do: other

  test "an identity without an icon uses priv/branding/icon.png when it is there", context do
    {module, dir} = application(context)
    path = write!(dir, "priv/branding/icon.png")

    assert expanded(Icon.files(nil, module)) == {:ok, [Path.expand(path)]}
  end

  test "an identity without an icon has none when priv/branding/icon.png is absent", context do
    {module, dir} = application(context)
    write!(dir, "priv/branding/other.png")

    assert Icon.files(nil, module) == :none
  end

  test "an explicit source wins over the conventional icon", context do
    {module, dir} = application(context)
    write!(dir, "priv/branding/icon.png")
    path = write!(dir, "priv/art/app.png")

    assert expanded(Icon.files(Icon.new!(source: "priv/art/app.png"), module)) ==
             {:ok, [Path.expand(path)]}
  end

  test "a directory source is its PNGs, in name order", context do
    {module, dir} = application(context)
    large = write!(dir, "priv/branding/set/icon-256.png")
    small = write!(dir, "priv/branding/set/icon-16.PNG")
    File.write!(Path.join(dir, "priv/branding/set/README.txt"), "sizes")

    assert expanded(Icon.files(Icon.new!(source: "priv/branding/set"), module)) ==
             {:ok, [Path.expand(small), Path.expand(large)]}
  end

  test "an explicit source that isn't there, or a directory without PNGs, is an error",
       context do
    {module, dir} = application(context)
    File.mkdir_p!(Path.join(dir, "priv/branding/empty"))

    assert {:error, {:icon_not_found, missing}} =
             Icon.files(Icon.new!(source: "priv/branding/missing.png"), module)

    assert String.ends_with?(missing, "priv/branding/missing.png")

    assert {:error, {:no_png_in_icon_directory, _dir}} =
             Icon.files(Icon.new!(source: "priv/branding/empty"), module)
  end

  # Takes away the right to list `dir` (Windows: a deny entry for Everyone; elsewhere its
  # mode) until the test ends.
  defp deny_listing!(dir) do
    case :os.type() do
      {:win32, _} ->
        native = Path.expand(dir) |> String.replace("/", "\\")
        {_, 0} = System.cmd("icacls", [native, "/deny", "*S-1-1-0:(RD)"])
        on_exit(fn -> System.cmd("icacls", [native, "/remove:d", "*S-1-1-0"]) end)

      _unix ->
        File.chmod!(dir, 0o000)
        on_exit(fn -> File.chmod!(dir, 0o755) end)
    end
  end

  test "an icon directory that can't be read is an error, not a crash", context do
    {module, dir} = application(context)
    set = Path.join(dir, "priv/branding/set")
    write!(dir, "priv/branding/set/icon-256.png")
    deny_listing!(set)

    # A superuser lists any directory; there is nothing to refuse then.
    if match?({:error, _reason}, File.ls(set)) do
      assert {:error, {:icon_unreadable, unreadable, _reason}} =
               Icon.files(Icon.new!(source: "priv/branding/set"), module)

      assert String.ends_with?(unreadable, "priv/branding/set")
    end
  end

  test "a module outside any OTP application has only an explicit icon to miss" do
    assert Icon.files(nil, GPUI.IconFixture.Unowned) == :none

    assert Icon.files(Icon.new!(source: "priv/branding/icon.png"), GPUI.IconFixture.Unowned) ==
             {:error, {:no_otp_application, GPUI.IconFixture.Unowned}}
  end
end
