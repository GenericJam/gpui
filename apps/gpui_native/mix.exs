defmodule GPUI.Native.MixProject do
  use Mix.Project

  # The precompiled NIFs' version too: GPUI.Native.NIF downloads release v<version>.
  @version "0.2.0-carascan.1"
  @source_url "https://github.com/elixir-crab/gpui"
  @umbrella_root __DIR__ |> Path.dirname() |> Path.dirname()
  # False when the package is fetched as a dependency (parent directory is not `apps`).
  @in_umbrella Path.basename(Path.dirname(__DIR__)) == "apps" and
                 File.exists?(Path.join(@umbrella_root, "mix.exs"))
  # `hex:` on a sibling makes `mix hex.build` list it as a package requirement, but Hex
  # then reads that sibling's own dependencies from mix.lock, where it has none: a build
  # started in this directory would leave out their dependencies. Only the Hex tasks get it.
  @hex_task Enum.any?(System.argv(), &(&1 in ~w(hex.build hex.publish)))

  def project do
    [
      app: :gpui_native,
      version: @version,
      build_path: project_path("_build", "_build"),
      config_path: project_path("config/config.exs", "config/config.exs"),
      deps_path: project_path("deps", "deps"),
      lockfile: project_path("mix.lock", "mix.lock"),
      elixir: "~> 1.20",
      elixirc_options: [check_cwd: false],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      description: "RustlerPrecompiled native GPUI hosts for GPUI.",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs(),
      elixirc_paths: elixirc_paths(Mix.env()),
      test_load_filters: [&load_test_file?/1],
      test_ignore_filters: [&ignore_test_file?/1],
      aliases: aliases()
    ]
  end

  defp aliases do
    if @in_umbrella,
      do: [
        "hex.build": [&write_native_build_inputs/1, "hex.build"],
        "hex.publish": [&write_native_build_inputs/1, "hex.publish"],
        "gpui.test.native": &test_native_from_root/1
      ],
      else: []
  end

  # The task runs from the umbrella root, which its test paths are relative to.
  defp test_native_from_root(args) do
    root_args =
      Enum.map(args, fn arg ->
        if File.exists?(arg), do: Path.relative_to(Path.expand(arg), @umbrella_root), else: arg
      end)

    Mix.raise("""
    mix gpui.test.native runs from the repository root, not apps/gpui_native:

        cd #{Path.relative_to(@umbrella_root, File.cwd!(), force: true)} && #{Enum.join(["mix", "gpui.test.native" | root_args], " ")}

    Test paths are relative to the root.
    """)
  end

  # The native crate and gpui-component name Zed by its repository alone, so a source
  # build without a lockfile resolves Zed's current main branch, whose crates no longer
  # match. The package carries a copy of the workspace Cargo.lock (generated, ignored by
  # git; inside the repository Cargo reads only the workspace lockfile), which pins
  # every Zed crate to the revision GPUI is tested against. It also carries copies of the
  # workspace's other build inputs in build-inputs/, the files the native sources' digest
  # (GPUI.Native.Precompiled.source_files/1) reads there, so it matches the repository's.
  defp write_native_build_inputs(_args) do
    File.cp!(Path.join(@umbrella_root, "Cargo.lock"), Path.join(__DIR__, "native/Cargo.lock"))

    for name <- ["Cargo.toml", ".cargo/config.toml", "rust-toolchain.toml"] do
      destination = Path.join([__DIR__, "build-inputs", name])
      File.mkdir_p!(Path.dirname(destination))
      File.cp!(Path.join(@umbrella_root, name), destination)
    end
  end

  def application, do: []

  defp project_path(umbrella_path, package_path) do
    if @in_umbrella, do: Path.join(@umbrella_root, umbrella_path), else: package_path
  end

  defp elixirc_paths(env) do
    if @in_umbrella and env in [:dev, :test, :e2e, :release],
      do: ["lib", Path.join(@umbrella_root, "dev")],
      else: ["lib"]
  end

  defp load_test_file?(path) do
    String.ends_with?(path, "_test.exs") and
      (Mix.env() == :e2e or not String.contains?(path, "e2e/")) and
      (Mix.target() == :native_test or not String.contains?(path, "test/gpui/test/native/"))
  end

  defp ignore_test_file?(path) do
    String.contains?(path, "support/") or
      String.contains?(path, "test/visual/scenarios/") or
      (Mix.target() != :native_test and String.contains?(path, "test/gpui/test/native/")) or
      (Mix.env() != :e2e and String.contains?(path, "e2e/"))
  end

  defp package do
    # The release's checksum manifest and native sources' digest, once it has them.
    files =
      Enum.filter(
        ["checksum-Elixir.GPUI.Native.NIF.exs", "native-sources.sha256"],
        &File.exists?/1
      ) ++ ~w(lib native build-inputs mix.exs README.md CHANGELOG.md LICENSE)

    [
      name: "gpui_native",
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: files,
      exclude_patterns: [~r{^native/(?:target|gpui/target)(?:/|$)}]
    ]
  end

  defp deps do
    [
      public_dependency(:gpui),
      public_dependency(:gpui_components),
      {:json_codec, "~> 0.2.3", only: [:dev, :test, :release], runtime: false},
      {:rustler, "~> 0.38.0", runtime: false},
      {:rustler_precompiled, "~> 0.9"},
      {:ex_doc, "~> 0.40.3", only: :dev, runtime: false}
    ]
  end

  defp public_dependency(app) do
    case System.get_env("GPUI_PACKAGE_VALIDATION_ROOT") do
      nil ->
        if @in_umbrella,
          do: {app, "== #{@version}", [in_umbrella: true] ++ hex(app)},
          else: {app, "== #{@version}"}

      root ->
        {app, path: Path.join(root, Atom.to_string(app)), override: true}
    end
  end

  defp hex(app), do: if(@hex_task, do: [hex: app], else: [])

  defp docs do
    [
      main: "GPUI.Display.Native",
      source_ref: "v#{@version}",
      filter_modules: &documented_module?/2,
      groups_for_modules: [
        Native: [GPUI.Display.Native, GPUI.Image]
      ]
    ]
  end

  defp documented_module?(module, _metadata),
    do: module in [GPUI.Display.Native, GPUI.Image]
end
