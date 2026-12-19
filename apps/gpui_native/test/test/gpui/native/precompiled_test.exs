defmodule GPUI.Native.PrecompiledTest do
  use ExUnit.Case, async: true

  alias GPUI.Native.Precompiled

  @moduletag :tmp_dir

  @version "0.2.0-carascan.1"
  @target "x86_64-pc-windows-msvc"
  @artifact "gpui_nif-v0.2.0-carascan.1-nif-2.15-x86_64-pc-windows-msvc--vanilla-inspect.dll.tar.gz"

  # A Hex or git dependency of a published release: the manifest has the artifact and
  # the sources are the release's.
  defp released(overrides \\ []) do
    Keyword.merge(
      [
        build_from_source?: false,
        checkout?: false,
        target: @target,
        variant: "vanilla-inspect",
        version: @version,
        checksums: %{@artifact => "sha256:abc"},
        released_sources: "digest",
        sources: fn -> "digest" end
      ],
      overrides
    )
  end

  defp env(vars), do: &Map.get(vars, &1)

  describe "select/1" do
    test "a fetched dependency with the artifact in the checksum manifest loads it" do
      assert Precompiled.select(released()) == {:precompiled, @artifact}
    end

    test "a source checkout builds from source, whatever is published" do
      assert Precompiled.select(released(checkout?: true)) == {:source, :checkout}
    end

    test "GPUI_BUILD_FROM_SOURCE builds from source" do
      assert Precompiled.select(released(build_from_source?: true)) == {:source, :requested}
    end

    test "without the artifact in the manifest it builds from source" do
      assert Precompiled.select(released(checksums: %{})) == {:source, :no_checksum}

      # A manifest of another release (version) doesn't name this one.
      other = %{String.replace(@artifact, "carascan.1", "carascan.2") => "sha256:abc"}
      assert Precompiled.select(released(checksums: other)) == {:source, :no_checksum}
    end

    test "native sources that changed since the release build from source" do
      assert Precompiled.select(released(sources: fn -> "changed" end)) ==
               {:source, :sources_changed}

      # Without the released digest nothing is compared, or hashed.
      unhashed = released(released_sources: nil, sources: fn -> flunk("hashed") end)
      assert Precompiled.select(unhashed) == {:source, :sources_changed}
    end

    test "only hashes the sources when everything else allows the artifact" do
      hashed = fn -> flunk("hashed") end

      assert {:source, :checkout} = Precompiled.select(released(checkout?: true, sources: hashed))

      assert {:source, :no_checksum} =
               Precompiled.select(released(checksums: %{}, sources: hashed))
    end

    test "unpublished targets and variants build from source" do
      assert Precompiled.select(released(target: nil)) == {:source, :target}
      assert Precompiled.select(released(variant: "desktop-inspect")) == {:source, :variant}
    end
  end

  test "development builds select the -inspect variant, production and releases don't" do
    assert Precompiled.variant(env(%{}), :vanilla) == "vanilla-inspect"
    assert Precompiled.variant(env(%{"MIX_ENV" => "test"}), :vanilla) == "vanilla-inspect"

    assert Precompiled.variant(env(%{"MIX_ENV" => "dev"}), :gpui_component) ==
             "gpui-component-inspect"

    assert Precompiled.variant(env(%{"MIX_ENV" => "prod"}), :vanilla) == "vanilla"

    assert Precompiled.variant(env(%{"MIX_ENV" => "release"}), :gpui_component) ==
             "gpui-component"

    # Repository-only builds, which nothing publishes.
    assert Precompiled.variant(env(%{"MIX_ENV" => "e2e"}), :vanilla) == "desktop-inspect"

    assert Precompiled.variant(
             env(%{"MIX_TARGET" => "native_test", "MIX_ENV" => "prod"}),
             :vanilla
           ) ==
             "native_test-inspect"

    assert Precompiled.variant(env(%{"ZED_HEADLESS" => "1"}), :vanilla) == "vanilla"

    published = Precompiled.variants()

    assert Enum.sort(published) ==
             ~w(gpui-component gpui-component-inspect vanilla vanilla-inspect)
  end

  test "names artifacts as RustlerPrecompiled downloads them" do
    assert Precompiled.artifact(@version, @target, "vanilla-inspect") == @artifact

    assert Precompiled.artifact(@version, "aarch64-apple-darwin", "gpui-component") ==
             "libgpui_nif-v0.2.0-carascan.1-nif-2.15-aarch64-apple-darwin--gpui-component.so.tar.gz"
  end

  test "a path dependency on a git checkout is a source checkout; fetched dependencies aren't" do
    # Outside this repository, whose own .git would make every directory a checkout.
    tmp = Path.join(System.tmp_dir!(), "gpui-precompiled-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(tmp) end)

    # The fork's repository, which an application depends on by path (../gpui).
    repository = Path.join(tmp, "gpui")
    File.mkdir_p!(Path.join(repository, ".git"))
    File.mkdir_p!(Path.join(repository, "apps/gpui_native"))

    # An application in its own repository with gpui as a git dependency (its own clone)
    # and as a Hex package.
    app = Path.join(tmp, "app")
    deps = Path.join(app, "deps")
    File.mkdir_p!(Path.join(app, ".git"))
    File.mkdir_p!(Path.join(deps, "gpui_native/.git"))
    File.mkdir_p!(Path.join(deps, "gpui_native/apps/gpui_native"))
    File.mkdir_p!(Path.join(deps, "hex/gpui_native"))

    # A copy without git, as `git archive` makes.
    archive = Path.join(tmp, "archive/apps/gpui_native")
    File.mkdir_p!(archive)

    assert Precompiled.source_checkout?(Path.join(repository, "apps/gpui_native"), deps)
    refute Precompiled.source_checkout?(Path.join(deps, "gpui_native/apps/gpui_native"), deps)
    refute Precompiled.source_checkout?(Path.join(deps, "hex/gpui_native"), deps)
    refute Precompiled.source_checkout?(archive, deps)
  end

  describe "sources_digest/1" do
    # gpui_native beside gpui and gpui_components, as in `apps/` or unpacked packages.
    defp layout!(parent, lock) do
      for {path, contents} <- [
            {"gpui_native/native/src/lib.rs", "fn nif() {}\n"},
            {"gpui_native/native/Cargo.toml", "[package]\nname = \"gpui_nif\"\n"},
            {"gpui/native/src/lib.rs", "pub fn core() {}\n"},
            {"gpui_components/native/src/lib.rs", "pub fn components() {}\n"}
          ] do
        write!(Path.join(parent, path), contents)
      end

      write!(lock, "# lock\n")
      Path.join(parent, "gpui_native")
    end

    defp write!(path, contents) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end

    test "is the same for the same sources in the repository and in packages",
         %{tmp_dir: tmp} do
      repository = layout!(Path.join(tmp, "repo/apps"), Path.join(tmp, "repo/Cargo.lock"))

      packages =
        layout!(
          Path.join(tmp, "packages"),
          Path.join(tmp, "packages/gpui_native/native/Cargo.lock")
        )

      digest = Precompiled.sources_digest(repository)
      assert digest =~ ~r/^[0-9a-f]{64}$/
      assert Precompiled.sources_digest(packages) == digest

      # Build output and CRLF checkouts are the same sources.
      write!(Path.join(repository, "native/target/release/gpui_nif.dll"), "binary")
      write!(Path.join(tmp, "repo/apps/gpui/native/src/lib.rs"), "pub fn core() {}\r\n")
      assert Precompiled.sources_digest(repository) == digest
    end

    test "changes with any native source or the lockfile", %{tmp_dir: tmp} do
      root = layout!(Path.join(tmp, "repo/apps"), Path.join(tmp, "repo/Cargo.lock"))
      digest = Precompiled.sources_digest(root)

      write!(Path.join(tmp, "repo/apps/gpui_components/native/src/lib.rs"), "pub fn new() {}\n")
      changed = Precompiled.sources_digest(root)
      refute changed == digest

      write!(Path.join(tmp, "repo/Cargo.lock"), "# lock 2\n")
      refute Precompiled.sources_digest(root) == changed
    end
  end
end
