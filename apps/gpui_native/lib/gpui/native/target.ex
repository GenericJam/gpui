defmodule GPUI.Native.Target do
  @moduledoc """
  Native host-target classification used by precompiled artifact selection.

  The module is documented for maintainers and excluded from the
  `gpui_native` public API reference.
  """

  @doc """
  The Rust target triple of the published native archives for an Erlang system
  architecture (`:erlang.system_info(:system_architecture)`), or `nil` when none is
  published for it.
  """
  @spec triple(String.t()) :: String.t() | nil
  def triple(architecture) when is_binary(architecture) do
    cond do
      String.contains?(architecture, "linux") ->
        if String.starts_with?(architecture, "x86_64-") and
             String.ends_with?(architecture, "-linux-gnu") and
             not String.contains?(architecture, "musl"),
           do: "x86_64-unknown-linux-gnu"

      String.contains?(architecture, "apple-darwin") ->
        if String.starts_with?(architecture, "aarch64-"), do: "aarch64-apple-darwin"

      String.contains?(architecture, "windows") ->
        if String.starts_with?(architecture, "x86_64-"), do: "x86_64-pc-windows-msvc"

      true ->
        nil
    end
  end

  @doc """
  What a source build of the NIF needs that this machine lacks, as a message naming what
  to install, or `nil`: Rust's `cargo` on `PATH`, and on Windows the Microsoft C++ build
  tools that Rust's MSVC target links with (found as Visual Studio installs them, or in
  a developer prompt's `VCINSTALLDIR`; a `link.exe` on `PATH` may be Git's coreutils).

  Options (for tests): `:os` (`:os.type/0`), `:find_executable`
  (`System.find_executable/1`), `:env` (`System.get_env/1`) and `:vc_tools?` (whether
  Visual Studio reports its C++ tools installed).
  """
  @spec missing_build_tools(keyword()) :: String.t() | nil
  def missing_build_tools(opts \\ []) do
    os = Keyword.get(opts, :os, :os.type())
    find = Keyword.get(opts, :find_executable, &System.find_executable/1)
    env = Keyword.get(opts, :env, &System.get_env/1)
    vc_tools? = Keyword.get(opts, :vc_tools?, &vc_tools?/0)

    cond do
      find.("cargo") == nil ->
        toolchain =
          if match?({:win32, _}, os),
            do: " (on Windows its default x86_64-pc-windows-msvc toolchain)",
            else: ""

        """
        Building GPUI's native library from source needs Rust, and `cargo` isn't on PATH.
        Install Rust with rustup, https://rustup.rs#{toolchain}, then open a new shell.
        GPUI is built and tested with Rust 1.95.0.
        """

      match?({:win32, _}, os) and env.("VCINSTALLDIR") in [nil, ""] and not vc_tools?.() ->
        """
        Building GPUI's native library on Windows needs the Microsoft C++ build tools
        (MSVC's link.exe and a Windows SDK), which Rust's MSVC toolchain links with, and
        none were found. Install Visual Studio 2022 Build Tools,
        https://visualstudio.microsoft.com/visual-cpp-build-tools/, with the
        "Desktop development with C++" workload, then open a new shell.
        """

      true ->
        nil
    end
  end

  # Whether Visual Studio's installer knows an installation with the x64 C++ tools, as
  # Rust's MSVC target finds them.
  defp vc_tools? do
    vswhere =
      Path.join([
        System.get_env("ProgramFiles(x86)") || "C:/Program Files (x86)",
        "Microsoft Visual Studio/Installer/vswhere.exe"
      ])

    File.exists?(vswhere) and
      match?(
        {path, 0} when path != "",
        System.cmd(vswhere, ~w(-latest -products * -requires
            Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath))
      )
  end
end
