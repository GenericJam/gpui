defmodule GPUI.DevServer.MixProject do
  use Mix.Project

  @version "0.2.0-carascan.1"
  @source_url "https://github.com/elixir-crab/gpui"
  @umbrella_root __DIR__ |> Path.dirname() |> Path.dirname()
  # False when the package is fetched as a dependency (parent directory is not `apps`).
  @in_umbrella Path.basename(Path.dirname(__DIR__)) == "apps" and
                 File.exists?(Path.join(@umbrella_root, "mix.exs"))
  # `hex:` on a sibling makes `mix hex.build` list it as a package requirement, but Hex
  # then reads that sibling's own dependencies from mix.lock, where it has none: a build
  # started in this directory would leave out gpui's dependencies. Only the Hex tasks get it.
  @hex_task Enum.any?(System.argv(), &(&1 in ~w(hex.build hex.publish)))

  def project do
    [
      app: :gpui_dev,
      version: @version,
      build_path: project_path("_build", "_build"),
      config_path: project_path("config/config.exs", "config/config.exs"),
      deps_path: project_path("deps", "deps"),
      lockfile: project_path("mix.lock", "mix.lock"),
      elixir: "~> 1.20",
      elixirc_options: [check_cwd: false],
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      description:
        "Development server for GPUI applications: an MCP endpoint and dashboard that let agents launch, drive and inspect running apps.",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs()
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp project_path(umbrella_path, package_path) do
    if @in_umbrella, do: Path.join(@umbrella_root, umbrella_path), else: package_path
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp package do
    [
      name: "gpui_dev",
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp deps do
    [
      gpui_dependency(),
      # The HTTP server for `mix gpui.server` only: the other tasks need none, so an app
      # depending on gpui_dev adds Bandit itself to run the server.
      {:bandit, "~> 1.5", optional: true},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.2.8"},
      {:ex_doc, "~> 0.40.3", only: :dev, runtime: false}
    ]
  end

  defp gpui_dependency do
    case System.get_env("GPUI_PACKAGE_VALIDATION_ROOT") do
      nil ->
        if @in_umbrella,
          do: {:gpui, "== #{@version}", [in_umbrella: true] ++ hex(:gpui)},
          else: {:gpui, "== #{@version}"}

      root ->
        {:gpui, path: Path.join(root, "gpui"), override: true}
    end
  end

  defp hex(app), do: if(@hex_task, do: [hex: app], else: [])

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md"],
      filter_modules: &documented_module?/2
    ]
  end

  defp documented_module?(module, _metadata),
    do:
      module in [
        GPUI.DevServer,
        Mix.Tasks.Gpui.Server,
        Mix.Tasks.Gpui.Smoke,
        Mix.Tasks.Gpui.Record,
        Mix.Tasks.Gpui.Gen.FlowTest,
        Mix.Tasks.Gpui.Monkey
      ]
end
