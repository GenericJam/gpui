defmodule GPUI.Native.Precompiled do
  @moduledoc """
  Whether `GPUI.Native.NIF` loads a precompiled release artifact or builds from source,
  and the names and source fingerprint the precompiled-NIF workflow publishes.

  A precompiled artifact is used only when all of these hold:

    * nothing asks for a source build: `GPUI_BUILD_FROM_SOURCE`, or RustlerPrecompiled's
      own `RUSTLER_PRECOMPILED_FORCE_BUILD_ALL` / `:force_build_all` /
      `:force_build, gpui_native: true` (`source_requested?/2`);
    * gpui_native isn't a source checkout: a git working tree outside the project's
      `deps/` (the GPUI repository, or an application's path dependency on it);
    * the machine is a published target and the build a published variant (`vanilla`,
      `gpui-component`, each with `-inspect` for development builds; not `headless`,
      `desktop` or `native_test`);
    * `checksum-Elixir.GPUI.Native.NIF.exs` has the artifact for this version, target and
      variant;
    * the native sources are the ones the release was built from: their digest
      (`sources_digest/1`) is the one in `native-sources.sha256`. A dependency on a
      branch that changed its native code after the release builds from source instead
      of loading a library without its new NIFs.

  The module is documented for maintainers and excluded from the `gpui_native` public
  API reference.
  """

  @nif_version "2.15"
  @variant_atoms ~w(vanilla gpui-component vanilla-inspect gpui-component-inspect)a
  @variants Enum.map(@variant_atoms, &Atom.to_string/1)

  # The crate and the path dependencies it builds with, relative to gpui_native's
  # directory: the same in the repository, a git dependency and unpacked Hex packages.
  @source_dirs ["native", "../gpui/native", "../gpui_components/native"]

  # The workspace files that shape a build besides the crates: the manifest (members,
  # [patch]), Cargo's configuration and the pinned toolchain. A Hex package carries
  # copies in `build-inputs/` (gpui_native's `hex.build` alias writes them).
  @workspace_inputs ["Cargo.toml", ".cargo/config.toml", "rust-toolchain.toml"]

  @typedoc "Why a build compiles the NIF from source."
  @type source_reason ::
          :requested | :checkout | :target | :variant | :no_checksum | :sources_changed

  @doc "The build variants the workflow publishes for every target."
  @spec variants() :: [String.t()]
  def variants, do: @variants

  @doc "`variants/0` as atoms, the names RustlerPrecompiled's `:variants` option takes."
  @spec variant_atoms() :: [atom()]
  def variant_atoms, do: @variant_atoms

  @doc "The file, beside the checksum manifest, holding the released sources' digest."
  @spec sources_file() :: String.t()
  def sources_file, do: "native-sources.sha256"

  @doc """
  The RustlerPrecompiled archive name of `variant` for `version` and the Rust `target`
  triple, as the workflow uploads it and the checksum manifest names it.
  """
  @spec artifact(String.t(), String.t(), String.t()) :: String.t()
  def artifact(version, target, variant) do
    {prefix, extension} =
      if String.contains?(target, "windows"), do: {"", "dll"}, else: {"lib", "so"}

    "#{prefix}gpui_nif-v#{version}-nif-#{@nif_version}-#{target}--#{variant}.#{extension}.tar.gz"
  end

  @doc """
  Whether a build carries window capture (`inspect`): development builds, any `MIX_ENV`
  except `prod` and `release`, and the native-test target, but not `ZED_HEADLESS=1`.
  `env` reads an environment variable (`System.get_env/1`).
  """
  @spec inspect?((String.t() -> String.t() | nil)) :: boolean()
  def inspect?(env) do
    env.("ZED_HEADLESS") != "1" and
      (env.("MIX_TARGET") == "native_test" or
         (env.("MIX_ENV") || "dev") not in ["prod", "release"])
  end

  @doc """
  The build's name (`GPUI_NIF_VARIANT`): the host, or `native_test` / `desktop` /
  `headless` (`ZED_HEADLESS=1`, real GPUI without a desktop host) for those builds, then
  `-inspect` when it carries window capture. Only host builds are published.
  """
  @spec variant((String.t() -> String.t() | nil), :vanilla | :gpui_component) :: String.t()
  def variant(env, host) do
    base =
      cond do
        env.("MIX_TARGET") == "native_test" -> "native_test"
        env.("MIX_ENV") == "e2e" -> "desktop"
        env.("ZED_HEADLESS") == "1" -> "headless"
        host == :vanilla -> "vanilla"
        host == :gpui_component -> "gpui-component"
        true -> raise ArgumentError, "unsupported GPUI native host: #{inspect(host)}"
      end

    if inspect?(env), do: base <> "-inspect", else: base
  end

  @doc """
  Whether the build asks for the NIF from source: `GPUI_BUILD_FROM_SOURCE=1`, or what
  makes RustlerPrecompiled itself build from source, read as it reads them:
  `:force_build_all` in `config` (the `:rustler_precompiled` application's), else
  `RUSTLER_PRECOMPILED_FORCE_BUILD_ALL=1`, or `:force_build` naming `gpui_native`.
  """
  @spec source_requested?((String.t() -> String.t() | nil), keyword()) :: boolean()
  def source_requested?(env, config) do
    force_all =
      case Keyword.get(config, :force_build_all) do
        nil -> env.("RUSTLER_PRECOMPILED_FORCE_BUILD_ALL") in ["1", "true"]
        configured -> configured != false
      end

    env.("GPUI_BUILD_FROM_SOURCE") in ["1", "true"] or force_all or
      Keyword.get(Keyword.get(config, :force_build) || [], :gpui_native) not in [nil, false]
  end

  @doc """
  Whether gpui_native at `root` is a source checkout, which always builds from source:
  inside a git working tree and not fetched into the project's dependencies directory
  `deps_path` (Mix clones git dependencies there and unpacks Hex packages there).
  """
  @spec source_checkout?(Path.t(), Path.t()) :: boolean()
  def source_checkout?(root, deps_path) do
    root = Path.expand(root)
    fetched? = String.starts_with?(root <> "/", Path.expand(deps_path) <> "/")

    not fetched? and
      root
      |> Stream.iterate(&Path.dirname/1)
      |> Enum.reduce_while(false, fn dir, _found ->
        cond do
          File.exists?(Path.join(dir, ".git")) -> {:halt, true}
          Path.dirname(dir) == dir -> {:halt, false}
          true -> {:cont, false}
        end
      end)
  end

  @doc """
  Chooses between the precompiled artifact and a source build:
  `{:precompiled, artifact}` or `{:source, reason}`.

  Facts: `:build_from_source?`, `:checkout?`, `:target` (the Rust triple, `nil` when
  nothing is published for this machine), `:variant`, `:version`, `:checksums` (the
  manifest's map), `:released_sources` (the digest in `native-sources.sha256`, or `nil`)
  and `:sources` (a function computing this copy's digest, called only when everything
  else allows the artifact).
  """
  @spec select(keyword()) :: {:precompiled, String.t()} | {:source, source_reason()}
  def select(facts) do
    target = facts[:target]
    variant = Keyword.fetch!(facts, :variant)
    released = facts[:released_sources]

    artifact = target && artifact(Keyword.fetch!(facts, :version), target, variant)

    cond do
      facts[:build_from_source?] ->
        {:source, :requested}

      facts[:checkout?] ->
        {:source, :checkout}

      target == nil ->
        {:source, :target}

      variant not in @variants ->
        {:source, :variant}

      not Map.has_key?(Keyword.fetch!(facts, :checksums), artifact) ->
        {:source, :no_checksum}

      released == nil or released != Keyword.fetch!(facts, :sources).() ->
        {:source, :sources_changed}

      true ->
        {:precompiled, artifact}
    end
  end

  @doc "Why a dependency builds from source, for the build's output; `nil` when expected."
  @spec explain(source_reason(), String.t()) :: String.t() | nil
  def explain(reason, artifact_description)
  def explain(reason, _description) when reason in [:requested, :checkout], do: nil
  def explain(:target, _description), do: "no precompiled NIF is published for this machine"
  def explain(:variant, description), do: "no precompiled NIF is published for #{description}"

  def explain(:no_checksum, description),
    do: "checksum-Elixir.GPUI.Native.NIF.exs has no precompiled NIF for #{description}"

  def explain(:sources_changed, description),
    do:
      "the native sources changed since the release that published #{description} " <>
        "(native-sources.sha256)"

  @doc "The checksum manifest's map, or an empty map without one."
  @spec read_checksums(Path.t()) :: %{String.t() => String.t()}
  def read_checksums(path) do
    if File.regular?(path) do
      {checksums, _binding} = Code.eval_file(path)
      checksums
    else
      %{}
    end
  end

  @doc "The released sources' digest in `path`, or `nil` without one."
  @spec read_sources(Path.t()) :: String.t() | nil
  def read_sources(path) do
    case File.read(path) do
      {:ok, contents} -> String.trim(contents)
      {:error, _reason} -> nil
    end
  end

  @doc """
  The files a native build of gpui_native at `root` compiles from, as `{name, path}`:
  the crate and its path dependencies (gpui's and gpui_components' crates), named
  relative to gpui_native's parent directory, and the workspace's build inputs, named
  `workspace/<file>`: the Cargo lockfile, the workspace manifest, `.cargo/config.toml`
  and `rust-toolchain.toml`. In the repository or a git dependency (gpui_native in an
  `apps` directory) they are the workspace root's; a Hex package has the lockfile in
  `native/` and copies of the others in `build-inputs/`. `target` directories are left
  out.
  """
  @spec source_files(Path.t()) :: [{String.t(), Path.t()}]
  def source_files(root) do
    root = Path.expand(root)
    apps = Path.dirname(root)
    package_lock = Path.join(root, "native/Cargo.lock")

    inputs =
      if Path.basename(apps) == "apps" do
        workspace = Path.dirname(apps)
        for name <- ["Cargo.lock" | @workspace_inputs], do: {name, Path.join(workspace, name)}
      else
        [
          {"Cargo.lock", package_lock}
          | for(name <- @workspace_inputs, do: {name, Path.join([root, "build-inputs", name])})
        ]
      end

    sources =
      for dir <- @source_dirs,
          file <- files_under(Path.expand(dir, root)),
          file != package_lock,
          do: {Path.relative_to(file, apps), file}

    workspace = for {name, file} <- inputs, File.regular?(file), do: {"workspace/" <> name, file}
    Enum.sort(workspace ++ sources)
  end

  @doc """
  The digest of the native sources of gpui_native at `root` (`source_files/1`): SHA-256
  over each file's name and the SHA-256 of its contents, CRLF line endings read as LF.
  The same sources give the same digest in every layout and checkout.
  """
  @spec sources_digest(Path.t()) :: String.t()
  def sources_digest(root) do
    root
    |> source_files()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {name, file}, acc ->
      contents = file |> File.read!() |> String.replace("\r\n", "\n")
      :crypto.hash_update(acc, [name, 0, :crypto.hash(:sha256, contents)])
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp files_under(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names -- ["target"], fn name ->
          path = Path.join(dir, name)
          if File.dir?(path), do: files_under(path), else: [path]
        end)

      {:error, _reason} ->
        []
    end
  end
end
