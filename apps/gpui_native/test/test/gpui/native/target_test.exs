defmodule GPUI.Native.TargetTest do
  use ExUnit.Case, async: true

  test "recognizes supported runtime architecture names independently of Cargo vendors" do
    assert GPUI.Native.Target.precompiled?("x86_64-pc-linux-gnu")
    assert GPUI.Native.Target.precompiled?("x86_64-unknown-linux-gnu")
    assert GPUI.Native.Target.precompiled?("aarch64-apple-darwin")
    assert GPUI.Native.Target.precompiled?("x86_64-pc-windows")
    assert GPUI.Native.Target.precompiled?("x86_64-pc-windows-msvc")
  end

  test "a source build without Rust or, on Windows, the C++ build tools says what to install" do
    found = fn _name -> "/usr/bin/tool" end
    none = fn _name -> nil end
    no_env = fn _name -> nil end
    missing = &GPUI.Native.Target.missing_build_tools/1

    assert missing.(os: {:unix, :linux}, find_executable: none) =~ "Install Rust with rustup"
    assert missing.(os: {:unix, :linux}, find_executable: found) == nil

    windows = [os: {:win32, :nt}, find_executable: found, env: no_env]

    no_tools = missing.([{:vc_tools?, fn -> false end} | windows])
    assert no_tools =~ "Visual Studio 2022 Build Tools"
    assert no_tools =~ ~s("Desktop development with C++" workload)

    assert missing.([{:vc_tools?, fn -> true end} | windows]) == nil

    # A developer prompt has the tools set up, whatever the installer says.
    prompt = Keyword.put(windows, :env, &if(&1 == "VCINSTALLDIR", do: "C:/VS/VC/"))
    assert missing.([{:vc_tools?, fn -> false end} | prompt]) == nil

    assert missing.(os: {:win32, :nt}, find_executable: none) =~ "x86_64-pc-windows-msvc"
  end

  test "rejects architectures without published precompiled hosts" do
    refute GPUI.Native.Target.precompiled?("aarch64-unknown-linux-gnu")
    refute GPUI.Native.Target.precompiled?("x86_64-unknown-linux-musl")
    refute GPUI.Native.Target.precompiled?("x86_64-apple-darwin")
    refute GPUI.Native.Target.precompiled?("aarch64-pc-windows")
  end
end
