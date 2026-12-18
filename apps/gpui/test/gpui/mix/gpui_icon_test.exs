defmodule Mix.Tasks.Gpui.IconTest do
  # Changes the working directory and the native backend, which are the whole VM's.
  # The images themselves are checked with the native decoder in gpui_native's tests.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    shell = Mix.shell()
    backend = Application.get_env(:gpui, :native_backend)
    Mix.shell(Mix.Shell.Process)
    Application.put_env(:gpui, :native_backend, __MODULE__.MissingBackend)

    on_exit(fn ->
      Mix.shell(shell)

      if backend,
        do: Application.put_env(:gpui, :native_backend, backend),
        else: Application.delete_env(:gpui, :native_backend)
    end)

    project = Path.join(tmp_dir, "app")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "mix.exs"), "")
    source = Path.join(tmp_dir, "icon.png")

    File.write!(
      source,
      GPUI.Inspector.PNG.encode(:binary.copy(<<0, 0, 0, 255>>, 256 * 256), 256, 256)
    )

    %{project: project, source: source}
  end

  defp icon(dir, args), do: File.cd!(dir, fn -> Mix.Tasks.Gpui.Icon.run(args) end)

  test "without GPUI's native library it says so and installs nothing",
       %{project: project, source: source} do
    assert_raise Mix.Error,
                 ~r/decodes the image with GPUI's native library, which isn't available/,
                 fn ->
                   icon(project, ["--source", source])
                 end

    refute File.exists?(Path.join(project, "priv/branding/icon.png"))
  end

  test "refuses a source that doesn't exist", %{project: project} do
    assert_raise Mix.Error, ~r/Source file not found/, fn ->
      icon(project, ["--source", "missing.png"])
    end
  end

  test "runs only from a project root", %{tmp_dir: tmp, source: source} do
    outside = Path.join(tmp, "elsewhere")
    File.mkdir_p!(outside)

    assert_raise Mix.Error, ~r/No mix.exs found/, fn -> icon(outside, ["--source", source]) end
  end

  test "without a source it needs an installed icon", %{project: project} do
    assert_raise Mix.Error, ~r/No icon at priv\/branding\/icon.png/, fn -> icon(project, []) end
  end
end
