defmodule GPUI.Native.NIF do
  @moduledoc "Low-level Rustler NIF facade generated and selected at compile time."

  build_native? =
    System.get_env("GPUI_BUILD_FROM_SOURCE") in ["1", "true"] or
      Application.compile_env(:gpui_native, :build_native, true)

  skip_native? = System.get_env("GPUI_SKIP_NATIVE") in ["1", "true"]
  @compiled build_native? and not skip_native?

  @doc "Reports whether this build loaded the native NIF implementation."
  @spec compiled?() :: boolean()
  def compiled?, do: :persistent_term.get({__MODULE__, :compiled}, @compiled)

  if @compiled do
    version = Mix.Project.config()[:version]
    project_root = Mix.Project.project_file() |> Path.dirname() |> Path.expand()
    checksum = Path.join(project_root, "checksum-Elixir.GPUI.Native.NIF.exs")
    system_architecture = :erlang.system_info(:system_architecture) |> List.to_string()

    precompiled_target? = GPUI.Native.Target.precompiled?(system_architecture)

    source_checkout? =
      project_root
      |> Stream.unfold(fn
        nil ->
          nil

        path ->
          parent = Path.dirname(path)
          {path, if(parent == path, do: nil, else: parent)}
      end)
      |> Enum.any?(&File.exists?(Path.join(&1, ".git")))

    release_metadata? = Mix.env() == :release and source_checkout?

    # The carascan fork adds NIFs (set_fonts, set_menus, drag and drop…) that upstream's
    # precompiled v#{version} artifacts lack and publishes none of its own, so it always
    # builds from source, even from a copy without .git (a `git archive` or a Hex-style path).
    fork_native? = true

    force_build? =
      fork_native? or (source_checkout? and not release_metadata?) or
        System.get_env("GPUI_BUILD_FROM_SOURCE") in ["1", "true"] or
        not precompiled_target? or not File.exists?(checksum)

    host =
      case System.get_env("GPUI_NATIVE_HOST") do
        "vanilla" -> :vanilla
        "gpui_component" -> :gpui_component
        nil -> Application.compile_env(:gpui_native, [GPUI.Native, :host], :vanilla)
        value -> raise ArgumentError, "unsupported GPUI_NATIVE_HOST: #{inspect(value)}"
      end

    # Window capture (`inspect`) needs gpui's test-support features, which change how it
    # draws, so only development builds of the application (any MIX_ENV but prod and
    # release; precompiled artifacts are release builds) carry it.
    inspect? =
      System.get_env("ZED_HEADLESS") != "1" and
        (System.get_env("MIX_TARGET") == "native_test" or
           System.get_env("MIX_ENV", "dev") not in ["prod", "release"])

    source_variant =
      cond do
        System.get_env("MIX_TARGET") == "native_test" -> "native_test"
        System.get_env("MIX_ENV") == "e2e" -> "desktop"
        host == :vanilla -> "vanilla"
        host == :gpui_component -> "gpui-component"
        true -> raise ArgumentError, "unsupported GPUI native host: #{inspect(host)}"
      end

    # Development and production builds share priv/native, so they load different files.
    source_variant = if inspect?, do: source_variant <> "-inspect", else: source_variant

    features =
      cond do
        System.get_env("MIX_TARGET") == "native_test" -> ["native-test"]
        System.get_env("MIX_ENV") == "e2e" -> ["gpui-component-host"]
        System.get_env("ZED_HEADLESS") == "1" -> ["real-gpui"]
        host == :gpui_component -> ["gpui-component-host"]
        host == :vanilla -> ["vanilla-host"]
      end

    features = if inspect?, do: Enum.uniq(features ++ ["inspect"]), else: features

    # Rustler always copies a source build to `gpui_nif`, so copy that result
    # once to a target-specific load path before this module's on-load hook runs.
    # Subsequent Mix targets can then compile and load independently without
    # replacing the library already selected by another build directory.
    source_artifact = "gpui_nif_#{source_variant}"

    rustler_opts = [
      otp_app: :gpui_native,
      crate: "gpui_nif",
      path: "native",
      base_url: "https://github.com/elixir-crab/gpui/releases/download/v#{version}",
      version: version,
      targets: [
        "aarch64-apple-darwin",
        "x86_64-pc-windows-msvc",
        "x86_64-unknown-linux-gnu"
      ],
      nif_versions: ["2.15"],
      variants: %{
        "aarch64-apple-darwin" => [
          vanilla: fn -> host == :vanilla end,
          "gpui-component": fn -> host == :gpui_component end
        ],
        "x86_64-pc-windows-msvc" => [
          vanilla: fn -> host == :vanilla end,
          "gpui-component": fn -> host == :gpui_component end
        ],
        "x86_64-unknown-linux-gnu" => [
          vanilla: fn -> host == :vanilla end,
          "gpui-component": fn -> host == :gpui_component end
        ]
      },
      force_build: force_build?,
      default_features: false,
      features: features
    ]

    rustler_opts =
      if force_build? do
        # The library reports these (`native_build`, the inspector's `health`): this build's
        # name and the commit of the checkout it is built in (`-dirty` with uncommitted
        # changes), empty when that isn't known. Only a repository that tracks this crate
        # counts: gpui_native in a project's deps/ sits inside the project's repository.
        git = source_checkout? && System.find_executable("git")
        in_root = &System.cmd(git, &1, cd: project_root, stderr_to_stdout: true)
        tracked = ~w(ls-files --error-unmatch native/Cargo.toml)
        describe = ~w(describe --always --dirty --abbrev=40)

        commit =
          with git when is_binary(git) <- git,
               {_tracked, 0} <- in_root.(tracked),
               {described, 0} <- in_root.(describe) do
            String.trim(described)
          else
            _unknown -> ""
          end

        rustler_opts
        |> Keyword.put(:load_from, {:gpui_native, "priv/native/#{source_artifact}"})
        |> Keyword.put(:env, [{"GPUI_NIF_VARIANT", source_variant}, {"GPUI_NIF_COMMIT", commit}])
      else
        rustler_opts
      end

    # Without them Rustler fails with `cargo` :enoent or a linker error, naming nothing
    # to install.
    if force_build? do
      if missing = GPUI.Native.Target.missing_build_tools(), do: Mix.raise(missing)
    end

    use RustlerPrecompiled, rustler_opts

    if force_build? do
      extension = if match?({:win32, _}, :os.type()), do: ".dll", else: ".so"
      source = Path.join(project_root, "priv/native/gpui_nif#{extension}")
      file = "#{source_artifact}#{extension}"

      # The build's priv is normally a symlink to the project's. Where Mix can't make one
      # (Windows without Developer Mode) it is a copy, taken when Rustler finished, before
      # this file existed, so the file goes into both.
      for dir <- Enum.uniq([project_root, Mix.Project.app_path()]) do
        destination = Path.join([dir, "priv/native", file])
        File.mkdir_p!(Path.dirname(destination))
        # A new file renamed into place: a running app keeps the library it mapped
        # (copying over it in place rewrites that mapping and crashes the app).
        partial = "#{destination}.#{System.unique_integer([:positive])}.tmp"
        File.cp!(source, partial)
        File.rename!(partial, destination)
      end
    end
  end

  use GPUI.Native.Generated
end
