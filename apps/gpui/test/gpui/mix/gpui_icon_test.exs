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
