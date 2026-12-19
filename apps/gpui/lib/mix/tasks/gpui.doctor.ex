defmodule Mix.Tasks.Gpui.Doctor do
  @shortdoc "Checks your environment and project for common GPUI setup problems"
  @moduledoc """
  Checks the tools, repository, native build and project a GPUI application needs, and
  prints a specific fix for each problem. Modelled on mob's `mix mob.doctor`.

  Run it first when a build or an app isn't working:

      mix gpui.doctor

  ## What it checks

    1. **Tools** — `cargo`; the Rust toolchain against the `rust-toolchain.toml` that
       applies to `gpui_native`'s crate; on Windows the Microsoft C++ build tools; on
       Linux a display, libxkbcommon and fontconfig; on macOS Xcode and its Metal
       compiler (best effort: not yet verified on a Mac).
    2. **Repository** — in a git checkout, whether files are checked out with CRLF line
       endings (`core.autocrlf`), which `mix format --check-formatted` and generated-file
       checks report as changes; on Windows, whether Developer Mode is on (information).
    3. **Build** — the `gpui_native` libraries in `_build`, whether one is older than the
       native sources, and whether it loads.
    4. **Project** — the application module (`use GPUI.Application`), its identity and its
       icon, `priv/branding/icon.png`, checked as `mix gpui.icon` checks it.

  Each check prints ✓ (fine), ⚠ (works, with a limit or a risk) or ✗ (fails); ⚠ and ✗
  are followed by the fix. Exits non-zero if any check fails, so it can be used in
  scripts.

  The task compiles nothing itself, but Mix compiles a project's dependencies before it
  runs a task from one. When `gpui_native` can't compile (no Rust, or on Windows no C++
  build tools), that error names what to install and this task doesn't get to run.
  """

  use Mix.Task

  # gpui_native depends on gpui, so its modules are there only when an application
  # includes it; every use is behind the `:native_dir` probe, which is `nil` otherwise.
  @compile {:no_warn_undefined, GPUI.Native.Target}

  @icon "priv/branding/icon.png"
  @developer_mode_key "HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\AppModelUnlock"
  @recheckout "git rm --cached -r . -q && git reset --hard"

  @type level :: :ok | :warn | :fail
  @type check :: {level(), String.t(), String.t() | nil, String.t() | nil}

  @impl Mix.Task
  def run(_args) do
    # Puts the application's own modules on the code path, compiled or not.
    Mix.Task.run("loadpaths")
    report(sections())
  end

  @doc false
  # The report's sections: a title and its checks, `{level, label, detail, fix}`.
  #
  # Every system probe can be replaced (for tests): `:os` (`:os.type/0`),
  # `:find_executable` (`System.find_executable/1`), `:env` (`System.get_env/1`), `:cmd`
  # (`System.cmd/3` with stderr merged, `{"", 127}` when the program is missing),
  # `:vc_tools?` (passed to `GPUI.Native.Target.missing_build_tools/1`),
  # `:missing_build_tools`, `:root` (the project directory), `:native_dir`
  # (`gpui_native`'s directory, `nil` when it isn't a dependency), `:nif_dir` (its
  # `priv/native` in `_build`), `:native_status` (`{:loaded, host}`, `:not_compiled` or
  # `:not_loaded`), `:app` (`nil` in an umbrella), `:application_modules` (`{:ok,
  # modules}` or `:not_compiled`) and `:check_icon` (`mix gpui.icon`'s check).
  @spec sections(keyword()) :: [{String.t(), [check()]}]
  def sections(opts \\ []) do
    probes = probes(opts)

    [
      {"Tools", tools(probes)},
      {"Repository", repository(probes)},
      {"Build", build(probes)},
      {"Project", project(probes)}
    ]
  end

  @doc false
  # Prints the sections and a summary line; raises when a check failed.
  @spec report([{String.t(), [check()]}]) :: :ok
  def report(sections) do
    shell = Mix.shell()
    shell.info("")
    shell.info([:cyan, "=== GPUI Doctor ===", :reset])

    levels =
      Enum.flat_map(sections, fn {title, checks} ->
        shell.info(["\n", :bright, title, :reset])
        Enum.map(checks, &print_check/1)
      end)

    shell.info("")
    summary(Enum.count(levels, &(&1 == :fail)), Enum.count(levels, &(&1 == :warn)))
  end

  defp summary(failures, warnings) when failures > 0 do
    warn_str = if warnings > 0, do: [", ", :yellow, "#{warnings} warning(s)", :reset], else: []

    Mix.shell().info(
      [:red, "#{failures} failure(s)", :reset, warn_str] ++
        [" — fix the issues above and re-run ", :cyan, "mix gpui.doctor", :reset, "."]
    )

    Mix.raise("gpui.doctor: #{failures} check(s) failed")
  end

  defp summary(0, warnings) when warnings > 0 do
    Mix.shell().info([
      :yellow,
      "#{warnings} warning(s)",
      :reset,
      " — things work, with the limits or risks above."
    ])
  end

  defp summary(0, 0), do: Mix.shell().info([:green, "All checks passed.", :reset])

  # ── Probes ───────────────────────────────────────────────────────────────────

  defp probes(opts) do
    opts
    |> Map.new()
    |> Map.put_new_lazy(:os, &:os.type/0)
    |> Map.put_new(:find_executable, &System.find_executable/1)
    |> Map.put_new(:env, &System.get_env/1)
    |> Map.put_new(:cmd, &cmd/3)
    |> Map.put_new(:missing_build_tools, &GPUI.Native.Target.missing_build_tools/1)
    |> Map.put_new_lazy(:root, &File.cwd!/0)
    |> Map.put_new_lazy(:native_dir, &native_dir/0)
    |> Map.put_new_lazy(:nif_dir, fn ->
      Path.join([Mix.Project.build_path(), "lib", "gpui_native", "priv", "native"])
    end)
    |> Map.put_new(:native_status, &native_status/0)
    |> Map.put_new_lazy(:app, fn -> Mix.Project.config()[:app] end)
    |> Map.put_new(:application_modules, &application_modules/1)
    |> Map.put_new(:check_icon, &Mix.Tasks.Gpui.Icon.check/1)
  end

  defp cmd(executable, args, opts) do
    System.cmd(executable, args, [stderr_to_stdout: true] ++ opts)
  rescue
    ErlangError -> {"", 127}
  end

  defp native_dir do
    cond do
      path = Mix.Project.deps_paths()[:gpui_native] -> path
      Mix.Project.config()[:app] == :gpui_native -> File.cwd!()
      true -> nil
    end
  end

  defp native_status do
    backend = GPUI.Native.Backend.module()

    cond do
      not Code.ensure_loaded?(backend) -> :not_loaded
      not GPUI.Native.Backend.available?() -> :not_compiled
      true -> loaded_host()
    end
  end

  defp loaded_host do
    case GPUI.Native.Backend.host_info() do
      {:ok, host} -> {:loaded, host}
      _other -> {:loaded, :unknown}
    end
  end

  defp application_modules(app) do
    case Application.load(app) do
      :ok -> {:ok, Application.spec(app, :modules)}
      {:error, {:already_loaded, ^app}} -> {:ok, Application.spec(app, :modules)}
      {:error, _reason} -> :not_compiled
    end
  end

  # ── Tools ────────────────────────────────────────────────────────────────────

  defp tools(%{native_dir: nil}), do: [skipped("native build", "gpui_native isn't a dependency")]

  defp tools(probes) do
    List.flatten([cargo(probes), platform_tools(probes)])
  end

  defp cargo(%{find_executable: find} = probes) do
    case find.("cargo") do
      nil ->
        {:fail, "cargo", "not on PATH — gpui_native is built from source with it",
         missing_build_tools(probes)}

      path ->
        [{:ok, "cargo", path, nil}, rust(probes)]
    end
  end

  # `GPUI.Native.Target.missing_build_tools/1`, the check a source build makes before
  # it starts Cargo, with this report's probes.
  defp missing_build_tools(probes) do
    opts = [os: probes.os, find_executable: probes.find_executable, env: probes.env]

    opts =
      if Map.has_key?(probes, :vc_tools?), do: [{:vc_tools?, probes.vc_tools?} | opts], else: opts

    case probes.missing_build_tools.(opts) do
      nil -> nil
      message -> String.trim_trailing(message)
    end
  end

  defp rust(probes) do
    case toolchain_file(probes.native_dir) do
      nil -> rustc(probes, nil)
      {file, channel} -> pinned_rust(probes, Path.relative_to(file, probes.root), channel)
    end
  end

  # The rust-toolchain.toml rustup applies to gpui_native's crate: the nearest one in the
  # crate's directory or above it.
  defp toolchain_file(native_dir) do
    native_dir
    |> Path.join("native")
    |> Path.expand()
    |> Stream.unfold(fn
      nil -> nil
      dir -> {dir, if(Path.dirname(dir) == dir, do: nil, else: Path.dirname(dir))}
    end)
    |> Stream.map(&Path.join(&1, "rust-toolchain.toml"))
    |> Enum.find_value(&toolchain_channel/1)
  end

  defp toolchain_channel(file) do
    with {:ok, toml} <- File.read(file),
         [_, channel] <- Regex.run(~r/^\s*channel\s*=\s*"([^"]+)"/m, toml) do
      {file, channel}
    else
      _missing -> nil
    end
  end

  defp pinned_rust(%{env: env, find_executable: find} = probes, file, channel) do
    override = env.("RUSTUP_TOOLCHAIN")

    cond do
      override not in [nil, "", channel] ->
        {:warn, "Rust", "RUSTUP_TOOLCHAIN=#{override} overrides #{channel}, pinned by #{file}",
         "unset RUSTUP_TOOLCHAIN"}

      find.("rustup") ->
        rustup_toolchain(probes, file, channel)

      true ->
        rustc(probes, {file, channel})
    end
  end

  defp rustup_toolchain(%{cmd: cmd}, file, channel) do
    {out, _status} = cmd.("rustup", ["toolchain", "list"], [])

    installed? =
      out
      |> String.split("\n", trim: true)
      |> Enum.any?(&(&1 =~ ~r/^#{Regex.escape(channel)}(-|\s|$)/))

    if installed? do
      {:ok, "Rust", "#{channel}, pinned by #{file}", nil}
    else
      {:warn, "Rust",
       "#{channel}, pinned by #{file}, isn't installed — the first build downloads it",
       "rustup toolchain install #{channel}"}
    end
  end

  defp rustc(%{cmd: cmd}, pin) do
    case {cmd.("rustc", ["--version"], []), pin} do
      {{out, 0}, nil} ->
        {:ok, "Rust", String.trim(out), nil}

      {{out, 0}, {file, channel}} ->
        rustc_against(String.trim(out), file, channel)

      {{out, _status}, _pin} ->
        {:warn, "Rust", "rustc --version failed: #{String.trim(out)}",
         "Install Rust with rustup, https://rustup.rs"}
    end
  end

  defp rustc_against(version, file, channel) do
    if version =~ ~r/^rustc #{Regex.escape(channel)}\b/ or
         not (channel =~ ~r/^\d+\.\d+(\.\d+)?$/) do
      {:ok, "Rust", "#{version}, #{file} pins #{channel}", nil}
    else
      {:warn, "Rust", "#{version}, but #{file} pins #{channel}",
       "Install Rust with rustup, https://rustup.rs, which reads rust-toolchain.toml"}
    end
  end

  defp platform_tools(%{os: {:win32, _}} = probes), do: msvc(probes)

  defp platform_tools(%{os: {:unix, :linux}} = probes),
    do: [display(probes), xkbcommon(probes), fontconfig(probes)]

  defp platform_tools(%{os: {:unix, :darwin}} = probes), do: [xcode(probes), metal(probes)]
  defp platform_tools(_probes), do: []

  # Asked as if cargo were on PATH, so the C++ tools are checked whether it is or not.
  defp msvc(%{find_executable: find} = probes) do
    with_cargo = fn
      "cargo" -> "cargo"
      name -> find.(name)
    end

    case missing_build_tools(%{probes | find_executable: with_cargo}) do
      nil ->
        detail =
          if probes.env.("VCINSTALLDIR") in [nil, ""],
            do: "MSVC found (Visual Studio's x64 C++ tools)",
            else: "MSVC found (developer prompt, VCINSTALLDIR)"

        {:ok, "C++ build tools", detail, nil}

      fix ->
        {:fail, "C++ build tools",
         "MSVC's link.exe and a Windows SDK, which Rust's MSVC toolchain links with, aren't installed",
         fix}
    end
  end

  defp display(%{env: env}) do
    case Enum.find(["WAYLAND_DISPLAY", "DISPLAY"], &(env.(&1) not in [nil, ""])) do
      nil ->
        {:warn, "display", "neither WAYLAND_DISPLAY nor DISPLAY is set — windows can't open",
         "Run from a desktop session, or under Xvfb:  xvfb-run -a mix run --no-halt"}

      variable ->
        {:ok, "display", "#{variable}=#{env.(variable)}", nil}
    end
  end

  defp xkbcommon(probes) do
    pkg_config(
      probes,
      "libxkbcommon",
      ["xkbcommon", "xkbcommon-x11"],
      "sudo apt-get install libxkbcommon-dev libxkbcommon-x11-dev"
    )
  end

  defp fontconfig(%{env: env} = probes) do
    if env.("RUST_FONTCONFIG_DLOPEN") in [nil, ""] do
      pkg_config(
        probes,
        "fontconfig",
        ["fontconfig"],
        "sudo apt-get install libfontconfig-dev\n" <>
          "or load it at runtime instead:  RUST_FONTCONFIG_DLOPEN=1 mix compile"
      )
    else
      {:ok, "fontconfig", "loaded at runtime (RUST_FONTCONFIG_DLOPEN)", nil}
    end
  end

  defp pkg_config(%{find_executable: find, cmd: cmd}, label, packages, fix) do
    cond do
      find.("pkg-config") == nil ->
        {:warn, label, "not checked: pkg-config isn't on PATH", "sudo apt-get install pkg-config"}

      match?({_, 0}, cmd.("pkg-config", ["--exists" | packages], [])) ->
        {:ok, label, Enum.join(packages, ", "), nil}

      true ->
        {:fail, label, "development files for #{Enum.join(packages, " and ")} not found", fix}
    end
  end

  defp xcode(%{cmd: cmd}) do
    case cmd.("xcode-select", ["-p"], []) do
      {out, 0} ->
        xcode_path(String.trim(out))

      {_out, _status} ->
        {:fail, "Xcode (best effort)", "no developer tools selected", xcode_fix()}
    end
  end

  defp xcode_path(path) do
    if String.contains?(path, "CommandLineTools") do
      {:warn, "Xcode (best effort)",
       "only the Command Line Tools (#{path}); GPUI's Metal shaders need full Xcode", xcode_fix()}
    else
      {:ok, "Xcode (best effort)", path, nil}
    end
  end

  defp xcode_fix,
    do:
      "Install Xcode from the App Store, then:\n" <>
        "sudo xcode-select -s /Applications/Xcode.app"

  defp metal(%{cmd: cmd}) do
    case cmd.("xcrun", ["--find", "metal"], []) do
      {out, 0} ->
        {:ok, "Metal compiler (best effort)", String.trim(out), nil}

      {_out, _status} ->
        {:warn, "Metal compiler (best effort)", "xcrun can't find metal",
         "xcodebuild -downloadComponent MetalToolchain"}
    end
  end

  # ── Repository ───────────────────────────────────────────────────────────────

  defp repository(probes), do: List.flatten([line_endings(probes), developer_mode(probes)])

  # `git ls-files --eol` lists each tracked file's line endings in the index (`i/`) and
  # the working tree (`w/`) and its eol attribute (`attr/`).
  defp line_endings(%{cmd: cmd, root: root}) do
    case cmd.("git", ["ls-files", "--eol"], cd: root) do
      {out, 0} ->
        case eol_files(out) do
          [] -> skipped("line endings", "no files tracked by git")
          files -> eol_check(files, autocrlf(cmd, root))
        end

      {_out, _status} ->
        skipped("line endings", "not a git checkout")
    end
  end

  defp eol_files(listing),
    do: Regex.scan(~r/^i\/(\S*)\s+w\/(\S*)\s+attr\/([^\t]*)\t/m, listing, capture: :all_but_first)

  defp autocrlf(cmd, root) do
    case cmd.("git", ["config", "--get", "core.autocrlf"], cd: root) do
      {out, 0} -> String.trim(out)
      {_out, _status} -> "unset"
    end
  end

  defp eol_check(files, autocrlf) do
    eol_rule? = Enum.any?(files, fn [_index, _worktree, attr] -> attr =~ "eol=lf" end)
    crlf = Enum.count(files, &match?(["lf", "crlf", _attr], &1))

    cond do
      crlf > 0 ->
        {:warn, "line endings",
         "#{crlf} of #{length(files)} files are checked out with CRLF (core.autocrlf=#{autocrlf}) — " <>
           "mix format --check-formatted and generated-file checks report them as changed",
         crlf_fix(eol_rule?)}

      autocrlf == "true" and not eol_rule? ->
        {:warn, "line endings",
         "core.autocrlf=true and no .gitattributes eol rule — files checked out from now on get CRLF",
         "git config core.autocrlf input   (or add `* text=auto eol=lf` to .gitattributes)"}

      true ->
        {:ok, "line endings",
         "LF (core.autocrlf=#{autocrlf}#{if eol_rule?, do: ", .gitattributes eol=lf"})", nil}
    end
  end

  defp crlf_fix(true = _eol_rule?) do
    "Check the files out again with .gitattributes' LF (commit or stash your changes first):\n" <>
      @recheckout
  end

  defp crlf_fix(false = _eol_rule?) do
    "git config core.autocrlf input   (or add `* text=auto eol=lf` to .gitattributes)\n" <>
      "then check the files out again (commit or stash your changes first):\n" <> @recheckout
  end

  defp developer_mode(%{os: {:win32, _}, cmd: cmd}) do
    query = ["query", @developer_mode_key, "/v", "AllowDevelopmentWithoutDevLicense"]

    case cmd.("reg", query, []) do
      {out, 0} ->
        if out =~ ~r/REG_DWORD\s+0x1\b/,
          do: {:ok, "Developer Mode", "on — Mix links each dependency's priv into _build", nil},
          else: developer_mode_off()

      {_out, _status} ->
        developer_mode_off()
    end
  end

  defp developer_mode(_probes), do: []

  defp developer_mode_off,
    do:
      {:ok, "Developer Mode",
       "off — Mix copies each dependency's priv into _build instead of linking it, and the " <>
         "source build installs the NIF into both (information only)", nil}

  # ── Build ────────────────────────────────────────────────────────────────────

  defp build(%{native_dir: nil}),
    do: [skipped("native library", "gpui_native isn't a dependency")]

  defp build(probes) do
    case libraries(probes.nif_dir) do
      [] ->
        [
          {:warn, "native library",
           "not built yet in #{Path.relative_to(probes.nif_dir, probes.root)}",
           "mix compile   (the first build of the NIF takes several minutes)"}
        ]

      libraries ->
        newest = newest_source(Path.join(probes.native_dir, "native"))
        Enum.map(libraries, &library_check(&1, newest, probes)) ++ [load_check(probes)]
    end
  end

  defp libraries(nif_dir) do
    case File.ls(nif_dir) do
      {:ok, names} ->
        for name <- Enum.sort(names), name =~ ~r/^gpui_nif_.+\.(dll|so)$/ do
          {name, File.stat!(Path.join(nif_dir, name), time: :local).mtime}
        end

      {:error, _reason} ->
        []
    end
  end

  defp library_check({name, built}, {changed, source}, probes)
       when is_tuple(changed) and built < changed do
    {:warn, name,
     "built #{format_time(built)}, before #{Path.relative_to(source, probes.root)} changed " <>
       "(#{format_time(changed)})", "mix compile   (rebuilds it; several minutes)"}
  end

  defp library_check({name, built}, _newest, _probes),
    do: {:ok, name, "built #{format_time(built)}", nil}

  defp format_time(datetime), do: datetime |> NaiveDateTime.from_erl!() |> to_string()

  # The most recently changed native source: `{mtime, path}`, or `{nil, nil}` without any.
  defp newest_source(dir) do
    dir
    |> Path.expand()
    |> source_files()
    |> Enum.map(&{File.stat!(&1, time: :local).mtime, &1})
    |> Enum.max(fn -> {nil, nil} end)
  end

  defp source_files(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.flat_map(names -- ["target"], &source_files(dir, &1))
      {:error, _reason} -> []
    end
  end

  defp source_files(dir, name) do
    path = Path.join(dir, name)

    cond do
      File.dir?(path) -> source_files(path)
      Path.extname(name) == ".rs" or name in ["Cargo.toml", "Cargo.lock", "build.rs"] -> [path]
      true -> []
    end
  end

  defp load_check(%{native_status: status}) do
    case status.() do
      {:loaded, host} ->
        {:ok, "loads", "GPUI.Native.NIF (#{host} host)", nil}

      :not_compiled ->
        skipped("loads", "built without native code: build_native: false or GPUI_SKIP_NATIVE=1")

      :not_loaded ->
        {:fail, "loads", "GPUI.Native.NIF didn't load",
         "mix compile; if it still doesn't load, the error printed above names what's missing"}
    end
  end

  # ── Project ──────────────────────────────────────────────────────────────────

  defp project(%{app: nil}),
    do: [skipped("application", "umbrella project; run mix gpui.doctor in an application")]

  defp project(%{app: app} = probes) do
    case probes.application_modules.(app) do
      :not_compiled ->
        [
          {:warn, "application", "#{app} isn't compiled, so its modules can't be checked",
           "mix compile"}
        ]

      {:ok, modules} ->
        case Enum.filter(modules, &gpui_application?/1) do
          [] ->
            [
              {:warn, "application", "no module in #{app} uses GPUI.Application",
               "Define one with `use GPUI.Application` (guide: Your first application)"}
            ]

          applications ->
            Enum.flat_map(applications, &application_checks(&1, probes))
        end
    end
  end

  defp gpui_application?(module) do
    Code.ensure_loaded?(module) and
      GPUI.Application in List.flatten(
        Keyword.get_values(module.module_info(:attributes), :behaviour)
      )
  end

  defp application_checks(module, probes) do
    name = inspect(module)

    case identity(module) do
      {:ok, nil} ->
        [
          {:ok, "application", name, nil},
          {:warn, "identity",
           "#{name} defines no identity/0 — the windows go by the Erlang VM's name and icon",
           ~s|def identity, do: GPUI.Application.Identity.new!(id: "com.example.app", name: "App")|},
          default_icon_check(probes)
        ]

      {:ok, identity} ->
        [
          {:ok, "application", name, nil},
          {:ok, "identity", "#{identity.id} (#{identity.name})", nil},
          icon_check(identity.icon, module, probes)
        ]

      {:error, message} ->
        [
          {:ok, "application", name, nil},
          {:fail, "identity", "#{name}.identity/0 is invalid: #{message}",
           "Fix the identity; see GPUI.Application.Identity"}
        ]
    end
  end

  defp identity(module) do
    {:ok, GPUI.Application.identity(module)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp icon_check(nil, _module, probes), do: default_icon_check(probes)

  defp icon_check(icon, module, probes) do
    case GPUI.Application.Icon.files(icon, module) do
      {:ok, [path]} ->
        icon_result(icon.source, probes.check_icon.(path))

      {:ok, paths} ->
        paths
        |> Enum.map(probes.check_icon)
        |> Enum.find({:ok, nil, nil}, &match?({:error, _}, &1))
        |> icon_set_result(icon.source, length(paths))

      {:error, reason} ->
        {:fail, "icon", "#{icon.source}: #{inspect(reason)}",
         "Point the identity's icon at a PNG, or leave it out to use #{@icon}"}
    end
  end

  defp icon_set_result({:ok, _size, _warning}, source, count),
    do: {:ok, "icon", "#{source} (#{count} sizes)", nil}

  defp icon_set_result(error, source, _count), do: icon_result(source, error)

  defp default_icon_check(probes) do
    path = Path.join(probes.root, @icon)

    if File.regular?(path) do
      icon_result(@icon, probes.check_icon.(Path.relative_to_cwd(path)))
    else
      {:warn, "icon", "no #{@icon} — the windows keep the default icon",
       "mix gpui.icon --source PATH   (a square PNG, 1024×1024 recommended)"}
    end
  end

  defp icon_result(source, {:ok, {width, height}, nil}),
    do: {:ok, "icon", "#{source} (#{width}×#{height})", nil}

  defp icon_result(_source, {:ok, _size, warning}),
    do: {:warn, "icon", warning, "mix gpui.icon --source PATH   (with a 1024×1024 PNG)"}

  defp icon_result(source, {:error, :native_backend_unavailable}),
    do:
      {:warn, "icon", "#{source} not checked: GPUI's native library isn't available",
       "mix compile"}

  defp icon_result(_source, {:error, message}),
    do: {:fail, "icon", message, "mix gpui.icon --source PATH   (a square PNG, at least 256×256)"}

  # ── Output ───────────────────────────────────────────────────────────────────

  defp skipped(label, why), do: {:ok, label, "skipped (#{why})", nil}

  defp print_check({:ok, label, detail, _fix}) do
    Mix.shell().info(["  ", :green, "✓", :reset, " ", label | detail(detail, :faint)])
    :ok
  end

  defp print_check({level, label, detail, fix}) do
    {color, mark} = if level == :warn, do: {:yellow, "⚠"}, else: {:red, "✗"}
    Mix.shell().info(["  ", color, mark, :reset, " ", label | detail(detail, :normal)])
    if fix, do: Mix.shell().info(["      ", color, indent_fix(fix), :reset])
    level
  end

  defp detail(nil, _style), do: []
  defp detail(detail, :faint), do: [" — ", :faint, detail, :reset]
  defp detail(detail, :normal), do: [" — ", detail]

  # Continuation lines of a multi-line fix line up under its first line.
  defp indent_fix(fix), do: String.replace(fix, "\n", "\n      ")
end
