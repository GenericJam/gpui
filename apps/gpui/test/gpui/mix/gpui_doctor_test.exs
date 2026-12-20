defmodule Mix.Tasks.Gpui.DoctorTest do
  # The report changes the Mix shell, which is the whole VM's.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Gpui.Doctor

  @moduletag :tmp_dir

  defmodule WithIdentity do
    use GPUI.Application
    def identity, do: GPUI.Application.Identity.new!(id: "com.example.doctor", name: "Doctor")
    def mount(_args), do: {:ok, []}
  end

  defmodule WithoutIdentity do
    use GPUI.Application
    def mount(_args), do: {:ok, []}
  end

  defmodule BadIdentity do
    use GPUI.Application
    def identity, do: %GPUI.Application.Identity{id: "x", name: "Bad"}
    def mount(_args), do: {:ok, []}
  end

  defmodule UnknownIdentityField do
    use GPUI.Application
    def identity, do: GPUI.Application.Identity.new!(id: "com.example.x", name: "X", colour: 1)
    def mount(_args), do: {:ok, []}
  end

  defmodule NotAnIdentity do
    use GPUI.Application
    def identity, do: %{id: "com.example.x", name: "X"}
    def mount(_args), do: {:ok, []}
  end

  defmodule RaisingIdentity do
    use GPUI.Application
    def identity, do: raise("missing identity configuration")
    def mount(_args), do: {:ok, []}
  end

  defmodule WithIconSet do
    use GPUI.Application

    def identity,
      do:
        GPUI.Application.Identity.new!(
          id: "com.example.icons",
          name: "Icons",
          icon: GPUI.Application.Icon.new!(source: "priv/branding/icons")
        )

    def mount(_args), do: {:ok, []}
  end

  defmodule WithSmallIcon do
    use GPUI.Application

    def identity,
      do:
        GPUI.Application.Identity.new!(
          id: "com.example.small",
          name: "Small",
          icon:
            GPUI.Application.Icon.new!(
              source: "priv/branding/icon.png",
              small_source: "priv/branding/small.png"
            )
        )

    def mount(_args), do: {:ok, []}
  end

  # A gpui checkout with gpui_native's crate, one built NIF and a toolchain pin, and an
  # application whose only module uses GPUI.Application, with an icon; every probe
  # answers as a healthy Linux machine would.
  setup %{tmp_dir: tmp} do
    native_dir = Path.join(tmp, "gpui/apps/gpui_native")
    File.mkdir_p!(Path.join(native_dir, "native/src"))
    File.write!(Path.join(native_dir, "native/src/lib.rs"), "")
    File.write!(Path.join(tmp, "gpui/rust-toolchain.toml"), ~s([toolchain]\nchannel = "1.95.0"\n))

    nif_dir = Path.join(tmp, "app/_build/dev/lib/gpui_native/priv/native")
    File.mkdir_p!(nif_dir)
    File.write!(Path.join(nif_dir, "gpui_nif_vanilla-inspect.so"), "")
    root = Path.join(tmp, "app")
    File.mkdir_p!(Path.join(root, "priv/branding"))
    File.write!(Path.join(root, "priv/branding/icon.png"), "")

    probes = [
      os: {:unix, :linux},
      find_executable: &"/usr/bin/#{&1}",
      env: &if(&1 == "DISPLAY", do: ":0"),
      cmd: &cmd/3,
      missing_build_tools: fn _opts -> nil end,
      root: root,
      native_dir: native_dir,
      nif_dir: nif_dir,
      native_status: fn -> {:loaded, :vanilla} end,
      precompiled: fn -> nil end,
      native_host: :vanilla,
      app: :doctor_app,
      application_modules: fn :doctor_app -> {:ok, [WithIdentity]} end,
      check_icon: fn path ->
        send(self(), {:icon, path})
        {:ok, {1024, 1024}, nil}
      end
    ]

    %{probes: probes, root: root, native_dir: native_dir, nif_dir: nif_dir}
  end

  defp cmd("rustup", ["toolchain", "list"], _opts),
    do: {"stable-x86_64-unknown-linux-gnu\n1.95.0-x86_64-unknown-linux-gnu (active)\n", 0}

  defp cmd("rustc", ["--version"], _opts), do: {"rustc 1.95.0 (59807616e 2026-04-14)\n", 0}
  defp cmd("pkg-config", ["--exists" | _], _opts), do: {"", 0}

  defp cmd("git", ["ls-files", "--eol"], _opts),
    do: {"i/lf    w/lf    attr/                 \tmix.exs\n", 0}

  defp cmd("git", ["config", "--get", "core.autocrlf"], _opts), do: {"", 1}
  defp cmd(_exe, _args, _opts), do: {"", 127}

  defp with_cmd(probes, fun) do
    Keyword.put(probes, :cmd, fn exe, args, opts ->
      fun.(exe, args) || cmd(exe, args, opts)
    end)
  end

  defp checks(probes, section) do
    probes |> Doctor.sections() |> List.keyfind!(section, 0) |> elem(1)
  end

  defp check(probes, section, label) do
    probes |> checks(section) |> List.keyfind(label, 1)
  end

  test "a healthy setup passes every check", %{probes: probes} do
    for {_title, checks} <- Doctor.sections(probes), check <- checks do
      assert elem(check, 0) == :ok, inspect(check)
    end

    assert {:ok, "cargo", "/usr/bin/cargo", nil} = check(probes, "Tools", "cargo")
    assert {:ok, "Rust", "1.95.0, pinned by " <> file, nil} = check(probes, "Tools", "Rust")
    assert file =~ "gpui/rust-toolchain.toml"
    assert {:ok, "display", "DISPLAY=:0", nil} = check(probes, "Tools", "display")

    assert {:ok, "line endings", "LF (core.autocrlf=unset)", nil} =
             check(probes, "Repository", "line endings")

    assert {:ok, "identity", "com.example.doctor (Doctor)", nil} =
             check(probes, "Project", "identity")
  end

  describe "tools" do
    test "without cargo the fix is the source build's own message", %{probes: probes} do
      probes =
        probes
        |> Keyword.put(:find_executable, fn _name -> nil end)
        |> Keyword.put(:missing_build_tools, fn opts ->
          assert opts[:os] == {:unix, :linux}
          if opts[:find_executable].("cargo") == nil, do: "Install Rust with rustup.\n"
        end)

      assert {:fail, "cargo", _detail, "Install Rust with rustup."} =
               check(probes, "Tools", "cargo")

      refute check(probes, "Tools", "Rust")
    end

    test "on Windows the C++ build tools are checked whether or not cargo is there",
         %{probes: probes} do
      missing = fn opts ->
        cond do
          opts[:find_executable].("cargo") == nil -> "Install Rust."
          not opts[:vc_tools?].() -> "Install Visual Studio 2022 Build Tools."
          true -> nil
        end
      end

      windows =
        Keyword.merge(probes,
          os: {:win32, :nt},
          find_executable: fn _name -> nil end,
          missing_build_tools: missing,
          vc_tools?: fn -> false end
        )

      assert {:fail, "cargo", _detail, "Install Rust."} = check(windows, "Tools", "cargo")

      assert {:fail, "C++ build tools", _detail, "Install Visual Studio 2022 Build Tools."} =
               check(windows, "Tools", "C++ build tools")

      installed = Keyword.put(windows, :vc_tools?, fn -> true end)
      assert {:ok, "C++ build tools", _detail, nil} = check(installed, "Tools", "C++ build tools")
    end

    test "the pinned Rust must be the one installed and selected", %{probes: probes} do
      not_installed =
        with_cmd(probes, fn
          "rustup", _args -> {"stable-x86_64-unknown-linux-gnu (default)\n", 0}
          _exe, _args -> nil
        end)

      assert {:warn, "Rust", detail, "rustup toolchain install 1.95.0"} =
               check(not_installed, "Tools", "Rust")

      assert detail =~ "isn't installed"

      overridden = Keyword.put(probes, :env, &if(&1 == "RUSTUP_TOOLCHAIN", do: "nightly"))

      assert {:warn, "Rust", "RUSTUP_TOOLCHAIN=nightly overrides 1.95.0" <> _,
              "unset RUSTUP_TOOLCHAIN"} = check(overridden, "Tools", "Rust")

      # Without rustup, the rustc on PATH is compared with the pin.
      no_rustup = fn
        "rustup" -> nil
        name -> "/usr/bin/#{name}"
      end

      older =
        probes
        |> Keyword.put(:find_executable, no_rustup)
        |> with_cmd(fn
          "rustc", _args -> {"rustc 1.80.0 (abc 2024-07-21)\n", 0}
          _exe, _args -> nil
        end)

      assert {:warn, "Rust", "rustc 1.80.0 (abc 2024-07-21), but " <> detail, _fix} =
               check(older, "Tools", "Rust")

      assert detail =~ "gpui/rust-toolchain.toml pins 1.95.0"
    end

    test "on Linux a display, libxkbcommon and fontconfig", %{probes: probes} do
      bare =
        probes
        |> Keyword.put(:env, fn _name -> nil end)
        |> with_cmd(fn
          "pkg-config", ["--exists", "fontconfig"] -> {"", 1}
          "pkg-config", ["--exists", "xkbcommon" | _] -> {"", 1}
          _exe, _args -> nil
        end)

      assert {:warn, "display", _detail, "Run from a desktop session" <> _} =
               check(bare, "Tools", "display")

      assert {:fail, "libxkbcommon", _detail,
              "sudo apt-get install libxkbcommon-dev libxkbcommon-x11-dev"} =
               check(bare, "Tools", "libxkbcommon")

      assert {:fail, "fontconfig", _detail, fix} = check(bare, "Tools", "fontconfig")
      assert fix =~ "RUST_FONTCONFIG_DLOPEN=1 mix compile"

      dlopen = Keyword.put(bare, :env, &if(&1 == "RUST_FONTCONFIG_DLOPEN", do: "1"))
      assert {:ok, "fontconfig", _detail, nil} = check(dlopen, "Tools", "fontconfig")

      no_pkg_config =
        Keyword.put(probes, :find_executable, &if(&1 != "pkg-config", do: "/usr/bin/#{&1}"))

      assert {:warn, "libxkbcommon", "not checked: pkg-config isn't on PATH", _fix} =
               check(no_pkg_config, "Tools", "libxkbcommon")
    end

    test "on macOS Xcode and its Metal compiler, best effort", %{probes: probes} do
      mac =
        probes
        |> Keyword.put(:os, {:unix, :darwin})
        |> with_cmd(fn
          "xcode-select", ["-p"] -> {"/Library/Developer/CommandLineTools\n", 0}
          "xcrun", ["--find", "metal"] -> {"xcrun: error: unable to find utility \"metal\"", 72}
          _exe, _args -> nil
        end)

      assert {:warn, "Xcode (best effort)", detail, _fix} =
               check(mac, "Tools", "Xcode (best effort)")

      assert detail =~ "need full Xcode"

      assert {:warn, "Metal compiler (best effort)", _detail,
              "xcodebuild -downloadComponent MetalToolchain"} =
               check(mac, "Tools", "Metal compiler (best effort)")
    end

    test "are skipped without gpui_native", %{probes: probes} do
      probes = Keyword.put(probes, :native_dir, nil)

      assert [{:ok, "native build", "skipped (gpui_native isn't a dependency)", nil}] =
               checks(probes, "Tools")

      assert [{:ok, "native library", "skipped (gpui_native isn't a dependency)", nil}] =
               checks(probes, "Build")
    end

    test "are only a warning when nothing is built from source", %{probes: probes} do
      skipped =
        Keyword.merge(probes,
          native_build: :skipped,
          find_executable: fn _name -> nil end,
          missing_build_tools: fn _opts -> "Install Rust with rustup." end
        )

      assert {:warn, "cargo", detail, "Install Rust with rustup."} =
               check(skipped, "Tools", "cargo")

      assert detail =~ "needed only to build from source; this build has no native code"

      precompiled = Keyword.put(skipped, :native_build, :precompiled)
      assert {:warn, "cargo", detail, _fix} = check(precompiled, "Tools", "cargo")
      assert detail =~ "this build uses a precompiled NIF"

      # The default: a NIF module compiled without native code (build_native: false or
      # GPUI_SKIP_NATIVE=1) builds nothing from source.
      no_native =
        skipped
        |> Keyword.delete(:native_build)
        |> Keyword.put(:native_status, fn -> :not_compiled end)

      assert {:warn, "cargo", _detail, _fix} = check(no_native, "Tools", "cargo")
    end

    test "are skipped while gpui_native isn't compiled", %{probes: probes} do
      assert [{:ok, "native build", "skipped (gpui_native isn't compiled)", nil}] =
               checks(Keyword.put(probes, :missing_build_tools, nil), "Tools")
    end
  end

  describe "repository" do
    # `git ls-files --eol` listing `files` (`{index, worktree, attr, path}`), and an image
    # (neither LF nor CRLF).
    defp tracked(probes, files, autocrlf) do
      listing =
        Enum.map_join(files, fn {index, worktree, attr, path} ->
          "i/#{index} w/#{worktree} attr/#{attr} \t#{path}\n"
        end) <> "i/-text w/-text attr/                 \tpriv/branding/icon.png\n"

      with_cmd(probes, fn
        "git", ["ls-files" | _] -> {listing, 0}
        "git", ["config" | _] -> {autocrlf <> "\n", 0}
        _exe, _args -> nil
      end)
    end

    test "a CRLF checkout says how to check the files out again", %{probes: probes} do
      without_rule =
        tracked(probes, [{"lf", "crlf", "", "mix.exs"}, {"lf", "lf", "", "README.md"}], "true")

      assert {:warn, "line endings", detail, fix} =
               check(without_rule, "Repository", "line endings")

      assert detail =~ "1 of 3 files are checked out with CRLF (core.autocrlf=true)"
      assert fix =~ "git config core.autocrlf input"
      # Separate lines: Windows PowerShell 5.1 has no `&&`.
      assert fix =~ "\ngit rm --cached -r . -q\ngit reset --hard"

      rule = "text=auto eol=lf"

      with_rule =
        tracked(
          probes,
          [{"lf", "crlf", rule, "mix.exs"}, {"lf", "lf", rule, "README.md"}],
          "true"
        )

      assert {:warn, "line endings", _detail, fix} =
               check(with_rule, "Repository", "line endings")

      refute fix =~ "core.autocrlf"
      assert fix =~ "git rm --cached -r . -q\ngit reset --hard"
    end

    test "an eol=lf rule covers only its own files", %{probes: probes} do
      # `*.sh text eol=lf` alone: mix.exs has no rule, so checking out again isn't enough.
      scripts_only =
        tracked(
          probes,
          [{"lf", "crlf", "", "mix.exs"}, {"lf", "lf", "text eol=lf", "run.sh"}],
          "true"
        )

      assert {:warn, "line endings", _detail, fix} =
               check(scripts_only, "Repository", "line endings")

      assert fix =~ "git config core.autocrlf input"

      clean =
        tracked(
          probes,
          [{"lf", "lf", "", "mix.exs"}, {"lf", "lf", "text eol=lf", "run.sh"}],
          "true"
        )

      assert {:warn, "line endings", "core.autocrlf=true and not every text file" <> _, _fix} =
               check(clean, "Repository", "line endings")
    end

    test "a file that asks for CRLF may have it", %{probes: probes} do
      rule = "text=auto eol=lf"

      batch =
        tracked(
          probes,
          [{"lf", "lf", rule, "mix.exs"}, {"lf", "crlf", "text eol=crlf", "build.bat"}],
          "true"
        )

      assert {:ok, "line endings", "LF (core.autocrlf=true, .gitattributes eol=lf)", nil} =
               check(batch, "Repository", "line endings")
    end

    test "outside a git checkout line endings are skipped", %{probes: probes} do
      outside =
        with_cmd(probes, fn
          "git", _args -> {"fatal: not a git repository", 128}
          _exe, _args -> nil
        end)

      assert [{:ok, "line endings", "skipped (not a git checkout)", nil}] =
               checks(outside, "Repository")
    end

    test "Developer Mode on Windows is information, on or off", %{probes: probes} do
      windows = Keyword.put(probes, :os, {:win32, :nt})

      on =
        with_cmd(windows, fn
          "reg", _args ->
            {"    AllowDevelopmentWithoutDevLicense    REG_DWORD    0x1\n", 0}

          _exe, _args ->
            nil
        end)

      assert {:ok, "Developer Mode", "on" <> _, nil} = check(on, "Repository", "Developer Mode")

      off =
        with_cmd(windows, fn
          "reg", _args -> {"ERROR: The system was unable to find the specified registry key", 1}
          _exe, _args -> nil
        end)

      assert {:ok, "Developer Mode", "off" <> _, nil} = check(off, "Repository", "Developer Mode")
    end
  end

  describe "build" do
    test "compares only the library this build loads with the native sources",
         %{probes: probes, native_dir: native_dir, nif_dir: nif_dir} do
      hour_ago = System.os_time(:second) - 3600

      for name <- ["gpui_nif_gpui-component-inspect.so", "gpui_nif_vanilla-inspect.so"] do
        File.touch!(Path.join(nif_dir, name), hour_ago)
      end

      # Rustler's own copy, which the build renames per variant, isn't one of them.
      File.write!(Path.join(nif_dir, "gpui_nif.so"), "")
      File.touch!(Path.join(native_dir, "native/src/lib.rs"), hour_ago + 60)

      assert [
               {:ok, "gpui_nif_gpui-component-inspect.so", "present, built " <> _, nil},
               {:warn, "gpui_nif_vanilla-inspect.so", stale, "mix compile" <> _},
               {:ok, "loads", "GPUI.Native.NIF (vanilla host)", nil}
             ] = checks(probes, "Build")

      assert stale =~ "native/src/lib.rs changed"

      # GPUI_NATIVE_HOST, as for the NIF module, picks the other host's library.
      component =
        Keyword.put(probes, :env, &if(&1 == "GPUI_NATIVE_HOST", do: "gpui_component"))

      assert [
               {:warn, "gpui_nif_gpui-component-inspect.so", _stale, _fix},
               {:ok, "gpui_nif_vanilla-inspect.so", "present, built " <> _, nil},
               _loads
             ] = checks(component, "Build")

      # A production build loads the library without inspection, which isn't built.
      prod = Keyword.put(probes, :env, &if(&1 == "MIX_ENV", do: "prod"))

      assert {:warn, "gpui_nif_vanilla", "not built yet; this build loads it", _fix} =
               check(prod, "Build", "gpui_nif_vanilla")
    end

    test "says when nothing is built or the library doesn't load",
         %{probes: probes, nif_dir: nif_dir} do
      not_loading = Keyword.put(probes, :native_status, fn -> :not_loaded end)

      assert {:fail, "loads", "GPUI.Native.NIF didn't load", _fix} =
               check(not_loading, "Build", "loads")

      File.rm_rf!(nif_dir)

      assert [{:warn, "native library", "not built yet" <> _, "mix compile" <> _}] =
               checks(probes, "Build")
    end

    test "a precompiled release artifact is the library this build loads, not a stale one",
         %{probes: probes, native_dir: native_dir, nif_dir: nif_dir} do
      artifact =
        "libgpui_nif-v0.2.0-carascan.1-nif-2.15-x86_64-unknown-linux-gnu--vanilla-inspect"

      library = "#{artifact}.so"

      loads =
        "precompiled release 0.2.0-carascan.1 (x86_64-unknown-linux-gnu, vanilla-inspect); " <>
          "this build loads it"

      # Extracted with the release build's time, older than the checkout's sources.
      hour_ago = System.os_time(:second) - 3600
      File.touch!(Path.join(nif_dir, library), hour_ago)
      File.touch!(Path.join(native_dir, "native/src/lib.rs"), hour_ago + 60)

      precompiled =
        Keyword.put(probes, :precompiled, fn ->
          %{
            version: "0.2.0-carascan.1",
            target: "x86_64-unknown-linux-gnu",
            variant: "vanilla-inspect",
            artifact: "#{artifact}.so.tar.gz",
            checksum: "sha256:abc"
          }
        end)

      assert [
               {:ok, "gpui_nif_vanilla-inspect.so", "present, built " <> _, nil},
               {:ok, ^library, ^loads, nil},
               {:ok, "loads", "GPUI.Native.NIF (vanilla host)", nil}
             ] = checks(precompiled, "Build")

      # Without cargo nothing fails: it is needed only to build from source.
      no_cargo =
        Keyword.merge(precompiled,
          find_executable: fn _name -> nil end,
          missing_build_tools: fn _opts -> "Install Rust with rustup." end
        )

      assert {:warn, "cargo", detail, _fix} = check(no_cargo, "Tools", "cargo")
      assert detail =~ "this build uses a precompiled NIF"

      File.rm!(Path.join(nif_dir, library))

      assert {:warn, ^artifact, "not downloaded yet; this build loads it", "mix compile"} =
               check(precompiled, "Build", artifact)
    end
  end

  describe "project" do
    test "checks the installed icon as mix gpui.icon does", %{probes: probes, root: root} do
      icon = Path.join(root, "priv/branding/icon.png")

      assert {:ok, "icon", "priv/branding/icon.png (1024×1024)", nil} =
               check(probes, "Project", "icon")

      assert_received {:icon, path}
      assert Path.expand(path) == Path.expand(icon)

      File.rm!(icon)

      assert {:warn, "icon", "no priv/branding/icon.png" <> _, "mix gpui.icon --source PATH" <> _} =
               check(probes, "Project", "icon")

      File.write!(icon, "")

      for {result, level} <- [
            {{:ok, {512, 512}, "icon.png is 512×512; 1024×1024 is recommended"}, :warn},
            {{:error, "icon.png must be square; it is 512×256"}, :fail},
            {{:error, :native_backend_unavailable}, :warn}
          ] do
        probes = Keyword.put(probes, :check_icon, fn _path -> result end)
        assert {^level, "icon", _detail, _fix} = check(probes, "Project", "icon")
      end
    end

    test "checks the optional small icon when present and stays silent when absent",
         %{probes: probes, root: root} do
      probes =
        Keyword.put(probes, :check_small_icon, fn path ->
          send(self(), {:small_icon, path})
          {:ok, {64, 64}, nil}
        end)

      # Absent: exact same ok check, no warning, probe not called.
      assert {:ok, "icon", "priv/branding/icon.png (1024×1024)", nil} =
               check(probes, "Project", "icon")

      refute_received {:small_icon, _path}

      # Present and valid: mentioned in the icon check.
      small = Path.join(root, "priv/branding/icon-small.png")
      File.write!(small, "")

      assert {:ok, "icon",
              "priv/branding/icon.png (1024×1024), small priv/branding/icon-small.png (64×64)",
              nil} = check(probes, "Project", "icon")

      assert_received {:small_icon, path}
      assert Path.expand(path) == Path.expand(small)

      # Present and invalid: fails.
      bad =
        Keyword.put(probes, :check_small_icon, fn _path ->
          {:error, "icon-small.png is 16×16; a small icon must be at least 32×32"}
        end)

      assert {:fail, "icon", "icon-small.png is 16×16; a small icon must be at least 32×32",
              "mix gpui.icon --small-source PATH" <> _} = check(bad, "Project", "icon")

      # Present with unavailable native backend: warns.
      no_nif =
        Keyword.put(probes, :check_small_icon, fn _path ->
          {:error, :native_backend_unavailable}
        end)

      assert {:warn, "icon", detail, "mix compile"} = check(no_nif, "Project", "icon")
      assert detail =~ "small priv/branding/icon-small.png not checked"
    end

    test "checks an explicit small_source on the identity's icon", %{probes: probes} do
      explicit =
        Keyword.merge(probes,
          application_modules: fn _app -> {:ok, [WithSmallIcon]} end,
          icon_files: fn _icon, WithSmallIcon -> {:ok, ["/srv/app/priv/branding/icon.png"]} end,
          small_icon_file: fn _icon, WithSmallIcon ->
            {:ok, "/srv/app/priv/branding/small.png"}
          end,
          check_small_icon: fn "/srv/app/priv/branding/small.png" -> {:ok, {32, 32}, nil} end
        )

      assert {:ok, "icon",
              "priv/branding/icon.png (1024×1024), small priv/branding/small.png (32×32)", nil} =
               check(explicit, "Project", "icon")

      missing =
        Keyword.put(explicit, :small_icon_file, fn _icon, WithSmallIcon ->
          {:error, {:icon_not_found, "/srv/app/priv/branding/small.png"}}
        end)

      assert {:fail, "icon", detail, fix} = check(missing, "Project", "icon")
      assert detail =~ "priv/branding/small.png"
      assert fix =~ "small_source"
    end

    test "an icon set needs every image to decode and a master-sized largest one",
         %{probes: probes} do
      sizes = %{"16.png" => 16, "32.png" => 32, "128.png" => 128, "1024.png" => 1024}

      set =
        Keyword.merge(probes,
          application_modules: fn _app -> {:ok, [WithIconSet]} end,
          icon_files: fn _icon, WithIconSet -> {:ok, Map.keys(sizes)} end,
          decode_icon: fn path -> {:ok, {sizes[path], sizes[path]}} end
        )

      # Small images are what the set is for; only the largest gets mix gpui.icon's check.
      assert {:ok, "icon", "priv/branding/icons (4 sizes, the largest 1024×1024)", nil} =
               check(set, "Project", "icon")

      assert_received {:icon, "1024.png"}
      refute_received {:icon, _other}

      small = Keyword.put(set, :icon_files, fn _icon, _module -> {:ok, ["16.png", "128.png"]} end)

      assert {:warn, "icon", "priv/branding/icons (2 sizes): the largest is 128×128" <> _, _fix} =
               check(small, "Project", "icon")

      broken =
        Keyword.put(set, :decode_icon, fn
          "32.png" -> {:error, "invalid PNG signature"}
          path -> {:ok, {sizes[path], sizes[path]}}
        end)

      assert {:fail, "icon", "32.png isn't a PNG GPUI can show: invalid PNG signature", _fix} =
               check(broken, "Project", "icon")
    end

    test "a directory holding one PNG is a set, not a master icon", %{probes: probes} do
      app_dir = "/srv/app/lib/doctor_app"

      one =
        Keyword.merge(probes,
          application_modules: fn _app -> {:ok, [WithIconSet]} end,
          icon_files: fn _icon, WithIconSet ->
            {:ok, [Path.join(app_dir, "priv/branding/icons/128.png")]}
          end,
          decode_icon: fn _path -> {:ok, {128, 128}} end,
          check_icon: fn _path -> {:error, "is 128×128; an icon must be at least 256×256"} end
        )

      # The runtime takes a 128×128 set; only large icons are blurry.
      assert {:warn, "icon", "priv/branding/icons (1 size): the largest is 128×128" <> _, _fix} =
               check(one, "Project", "icon")

      # A source naming the PNG itself gets mix gpui.icon's check.
      file =
        Keyword.put(one, :icon_files, fn _icon, _module ->
          {:ok, [Path.join(app_dir, "priv/branding/icons")]}
        end)

      assert {:fail, "icon", "is 128×128; an icon must be at least 256×256", _fix} =
               check(file, "Project", "icon")
    end

    test "an application needs an identity, and a valid one", %{probes: probes} do
      without = Keyword.put(probes, :application_modules, fn _app -> {:ok, [WithoutIdentity]} end)

      assert {:warn, "identity", detail, "def identity" <> _} =
               check(without, "Project", "identity")

      assert detail =~ "#{inspect(WithoutIdentity)} defines no identity/0"

      for {module, message} <- [
            {BadIdentity, "reverse-DNS"},
            {UnknownIdentityField, "colour"},
            {NotAnIdentity, "no function clause"},
            {RaisingIdentity, "missing identity configuration"}
          ] do
        bad = Keyword.put(probes, :application_modules, fn _app -> {:ok, [module]} end)
        assert {:fail, "identity", detail, _fix} = check(bad, "Project", "identity")
        assert detail =~ message
      end
    end

    test "says when there is no application module to check", %{probes: probes} do
      none = Keyword.put(probes, :application_modules, fn _app -> {:ok, []} end)

      assert [{:warn, "application", "no module in doctor_app uses GPUI.Application", _fix}] =
               checks(none, "Project")

      uncompiled = Keyword.put(probes, :application_modules, fn _app -> :not_compiled end)

      assert [{:warn, "application", "doctor_app isn't compiled" <> _, "mix compile"}] =
               checks(uncompiled, "Project")

      assert [{:ok, "application", "skipped (umbrella project" <> _, nil}] =
               checks(Keyword.put(probes, :app, nil), "Project")
    end
  end

  describe "report" do
    setup do
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
    end

    test "prints each check with its fix and fails on a failure" do
      sections = [
        {"Tools", [{:ok, "cargo", "/usr/bin/cargo", nil}, {:fail, "Rust", "missing", "a\nb"}]},
        {"Project", [{:warn, "icon", "small", "mix gpui.icon --source PATH"}]}
      ]

      assert_raise Mix.Error, "gpui.doctor: 1 check(s) failed", fn -> Doctor.report(sections) end

      lines =
        for {:mix_shell, :info, [line]} <- Process.info(self(), :messages) |> elem(1), do: line

      assert "  ✓ cargo — /usr/bin/cargo" in lines
      assert "  ✗ Rust — missing" in lines
      assert "      a\n      b" in lines
      assert "  ⚠ icon — small" in lines

      assert "1 failure(s), 1 warning(s) — fix the issues above and re-run mix gpui.doctor." in lines
    end

    test "passes with warnings or none" do
      Doctor.report([{"Tools", [{:warn, "display", "unset", "xvfb-run"}]}])
      assert_received {:mix_shell, :info, ["1 warning(s) — " <> _]}

      Doctor.report([{"Tools", [{:ok, "cargo", nil, nil}]}])
      assert_received {:mix_shell, :info, ["  ✓ cargo"]}
      assert_received {:mix_shell, :info, ["All checks passed."]}
    end
  end
end
