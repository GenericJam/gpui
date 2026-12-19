defmodule GPUI.Native.DoctorTaskTest do
  # `mix gpui.doctor` (in gpui) with the source build's own check of the build tools,
  # `GPUI.Native.Target.missing_build_tools/1`, which only an app with gpui_native has.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "reports what a Windows source build lacks with the build's own messages",
       %{tmp_dir: tmp} do
    probes = [
      os: {:win32, :nt},
      find_executable: fn _name -> nil end,
      env: fn _name -> nil end,
      vc_tools?: fn -> false end,
      cmd: fn _executable, _args, _opts -> {"", 127} end,
      root: tmp,
      native_dir: tmp,
      nif_dir: tmp,
      native_build: :source,
      app: nil
    ]

    {"Tools", tools} = List.keyfind(Mix.Tasks.Gpui.Doctor.sections(probes), "Tools", 0)

    assert {:fail, "cargo", _detail, cargo_fix} = List.keyfind(tools, "cargo", 1)
    assert cargo_fix =~ "Install Rust with rustup"
    assert cargo_fix =~ "x86_64-pc-windows-msvc"

    assert {:fail, "C++ build tools", _detail, msvc_fix} =
             List.keyfind(tools, "C++ build tools", 1)

    assert msvc_fix =~ ~s("Desktop development with C++" workload)

    installed = Keyword.put(probes, :vc_tools?, fn -> true end)
    {"Tools", tools} = List.keyfind(Mix.Tasks.Gpui.Doctor.sections(installed), "Tools", 0)
    assert {:ok, "C++ build tools", _detail, nil} = List.keyfind(tools, "C++ build tools", 1)
  end
end
