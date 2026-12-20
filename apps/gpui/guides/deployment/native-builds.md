# Native builds and deployment

The published `gpui_native` package owns the RustlerPrecompiled loader and two
fixed, complete native hosts. `gpui` remains renderer-independent, while the
separately installed `gpui_components` package provides conventional component
schemas and Elixir builders for applications that select the `:gpui_component`
host.

## Native hosts

Both release hosts share one generated NIF boundary and one exact GPUI type
universe:

- `:vanilla` — a complete host built from vanilla GPUI and neutral primitives;
- `:gpui_component` — a complete host that statically links the separate
  `gpui-component` renderer library, assets, conventional controls, overlays,
  and theme integration.

Select one host at compile time:

```elixir
config :gpui_native, GPUI.Native, host: :vanilla
# or
config :gpui_native, GPUI.Native, host: :gpui_component
```

Exactly one final `cdylib` is loaded into `Elixir.GPUI.Native.NIF`. These are
alternative complete hosts, not a core dylib followed by a dynamically attached
component plugin. The component-capable host statically composes its Rust
libraries against the same pinned GPUI graph so windows, entities, resources,
and the event loop never cross a Rust shared-library ABI.

## Consumer compilation

An application that depends on `gpui_native` as a Hex package or a git dependency
(fetched into its `deps/`) loads a precompiled NIF when one is published for it, and
compiles from source otherwise. With a precompiled NIF:

1. Mix resolves `gpui_native` and its exact matching `gpui` release.
2. `gpui` compiles the generated backend-neutral `GPUI.Native` facade.
3. `gpui_native` reads the configured host at compile time.
4. `RustlerPrecompiled` selects the variant (the host, with `-inspect` for development
   builds), NIF ABI, and target triple.
5. It downloads the release archive, verifies its compressed SHA-256 against
   `checksum-Elixir.GPUI.Native.NIF.exs`, extracts it, and loads the NIF.
6. No RustQ, Cargo, Rust compiler, Node runtime, or source checkout is required.

`GPUI.Native.NIF` builds from source instead when any of these holds (for the last
three, a dependency's build prints which):

- `GPUI_BUILD_FROM_SOURCE=1` is set, or RustlerPrecompiled's own
  `RUSTLER_PRECOMPILED_FORCE_BUILD_ALL=1`, `config :rustler_precompiled,
  force_build_all: true` or `config :rustler_precompiled, :force_build, gpui_native: true`;
- `gpui_native` is a source checkout: a git working tree outside the project's `deps/`,
  as the repository itself or an application's path dependency on it (`../gpui`) is;
- nothing is published for the machine (see the targets below) or the build
  (`MIX_TARGET=native_test`, `MIX_ENV=e2e`, and `ZED_HEADLESS=1`, whose variant is
  `headless`);
- the checksum manifest has no archive for this version, target and variant (a version
  that isn't released yet);
- the native sources aren't the ones the release was built from: their digest differs
  from `native-sources.sha256`, which the release publishes with the checksums. The
  digest covers the three crates, the workspace's `Cargo.lock`, `Cargo.toml`,
  `.cargo/config.toml` and `rust-toolchain.toml` (a Hex package carries copies in
  `build-inputs/`). A git dependency on a branch whose native code changed after the
  release builds from source rather than load a library without its new NIFs.

`mix gpui.doctor` says which one an application has (its Build section names a
precompiled library's release), and the inspector's `health` reports a precompiled
library's release, target, variant, archive and checksum.

A precompiled build downloads its archive once, into RustlerPrecompiled's cache
(`RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH` moves it). Without the network and without a
cached archive, compilation stops with RustlerPrecompiled's download error. Build from
source then, with Rust installed (or set the `:force_build` configuration the error
suggests):

```bash
GPUI_BUILD_FROM_SOURCE=1 mix deps.compile gpui_native --force
```

RustQ runs only in the source umbrella. Its generated Rust decoders and Elixir
stubs/facade are committed before release.

## Development and production builds

A build for any `MIX_ENV` except `prod` and `release` adds the `inspect` cargo
feature: window capture for `GPUI.Inspector.screenshot/3`, which needs gpui's
test-support features (they make gpui draw every change as it happens and track entity
leaks). A source build writes it to its own `priv/native/gpui_nif_<host>-inspect`
library, so development and production builds don't overwrite each other; releases
publish it as its own archive (variant `<host>-inspect`), which development builds
download. Production builds and releases leave the feature out. See the
[inspector guide](../testing/inspector.md) for turning inspection on.

## Current platform status

Source builds and native window lifecycle behavior are validated on:

- `x86_64-unknown-linux-gnu` under X11 with Xvfb and Mesa Lavapipe;
- `aarch64-apple-darwin` with AppKit on ERTS's original process main thread;
- `x86_64-pc-windows-msvc` with the dedicated native GUI-thread host.

Published precompiled hosts target `x86_64-unknown-linux-gnu`,
`aarch64-apple-darwin`, and `x86_64-pc-windows-msvc`. Linux release artifacts
are built on Ubuntu 22.04 and must not require GLIBC symbols newer than
`GLIBC_2.35`; macOS archives are built and load-tested on Apple silicon;
Windows archives are built with MSVC and load-tested on x86-64 Windows. Native
Windows applications must be launched in an interactive desktop session;
Windows OpenSSH sessions are suitable for package and NIF checks but not for
creating desktop windows. Intel macOS remains a source-build development target
until matching native runtime evidence and release artifacts pass.

## Source builds

`gpui_native` packages the complete native workspace at
`apps/gpui_native/native`. The repository pins Rust 1.95.0 in
`rust-toolchain.toml`.

Force source compilation with:

```bash
GPUI_BUILD_FROM_SOURCE=1 mix compile
```

Disable native compilation for renderer-independent tooling with:

```bash
GPUI_SKIP_NATIVE=1 mix compile
```

The application-level configuration is:

```elixir
config :gpui_native, build_native: config_env() != :test
```

On Linux install:

```bash
sudo apt-get install libxkbcommon-dev libxkbcommon-x11-dev
```

On macOS install full Xcode and its Metal Toolchain.
`yeslogic-fontconfig-sys` can load Fontconfig dynamically:

```bash
RUST_FONTCONFIG_DLOPEN=1 GPUI_BUILD_FROM_SOURCE=1 mix compile
```

Before it starts Cargo, a source build checks that `cargo` is on `PATH` (and, on
Windows, that the C++ build tools are installed) and otherwise stops with a message
naming what to install.

`mix gpui.doctor`, run from the application's directory, checks all of this at once
and prints a fix for each problem: `cargo` and the Rust toolchain against
`rust-toolchain.toml`, the platform's build tools (Windows' C++ build tools; Linux's
display, libxkbcommon and fontconfig; macOS's Xcode and Metal), files checked out with
CRLF line endings, the NIF libraries in `_build` (and whether one is older than the
native sources or doesn't load), and the application's identity and icon. It exits
non-zero when a check fails.

### Windows

A source build on Windows needs:

- Rust from [rustup](https://rustup.rs) with its default MSVC toolchain
  (`x86_64-pc-windows-msvc`; GPUI is built with Rust 1.95.0);
- [Visual Studio 2022 Build Tools](https://visualstudio.microsoft.com/visual-cpp-build-tools/)
  with the "Desktop development with C++" workload, which brings MSVC (`link.exe`)
  and a Windows SDK. Rust finds them through the Visual Studio installer; no
  developer prompt is needed.

Open a new shell after installing either, so `PATH` has them. The first build of the
NIF compiles all of GPUI and takes several minutes; later builds are incremental.

Developer Mode (Settings › System › For developers) lets Mix symlink each dependency's
`priv` directory into `_build`. It isn't needed: without it Mix copies `priv`, and the
source build installs the NIF into both the package's `priv` and the build's copy.

### Compilation cache

Builds run with no `rustc-wrapper`. Cargo applies the GPUI repository's
`.cargo/config.toml` to applications that depend on GPUI by path, so it names none
(Windows couldn't run the repository's shell-script wrapper). Maintainers who use
zccache opt in from their shell or their own `~/.cargo/config.toml`, on macOS and
Linux:

```bash
export RUSTC_WRAPPER="$PWD/.githooks/rustc-wrapper"   # from the repository root
```

## Application icons

While the app runs, GPUI puts its icon (`priv/branding/icon.png`, and optional
`priv/branding/icon-small.png` for sizes of 32 px and below) on the windows. What
the operating system shows before that (the executable in Explorer, the app bundle in
Finder, the launcher entry on Linux) comes from files the package carries.
`mix gpui.icon --platforms` makes them from the same master (and small icon when
present) into `priv/branding/generated/` (see
[Identity and icon](../getting-started/first-application.md#identity-and-icon)). They are
in `priv`, so a release has them too, under `lib/<app>-<vsn>/priv/branding/generated/`.

With the small artwork present, Windows selects it by the icon's physical pixel size
(including DPI scaling). X11 publishes separate 16/32 px images alongside the 128 px
master; the window manager chooses a representation. The macOS Dock receives a
multi-resolution `.icns` image so AppKit can choose the small representation too.
Wayland continues to use the packaged hicolor theme icons.

- **Windows:** give the executable that starts the app the icon with
  [rcedit](https://github.com/electron/rcedit), before signing it:

  ```powershell
  rcedit-x64.exe MyApp.exe --set-icon priv\branding\generated\icon.ico
  ```

  Its 16–64 px entries are 32-bit bitmaps and the 256 px one a PNG, which Explorer, the
  taskbar and shortcuts use at every display scale.
- **macOS:** copy `icon.icns` into the bundle's `Contents/Resources/` and name it in
  `Contents/Info.plist`, without the extension:

  ```xml
  <key>CFBundleIconFile</key><string>icon</string>
  ```

- **Linux:** install the hicolor theme icons under the prefix and name them in the
  desktop entry, which is `<id>.desktop` for the identity's id so Wayland compositors
  match the windows to it:

  ```sh
  mkdir -p "$prefix/share/icons"
  cp -r priv/branding/generated/hicolor "$prefix/share/icons/"
  gtk-update-icon-cache -q -t "$prefix/share/icons/hicolor" || true
  # in $prefix/share/applications/<id>.desktop:  Icon=<id>
  ```

## Native development configurations

Repository CI checks:

- core-only, without real GPUI;
- headless real GPUI, without desktop linker dependencies;
- vanilla desktop GPUI without component integration;
- `gpui-component` desktop host with component integration;
- deterministic native-test and real desktop E2E configurations.

`ZED_HEADLESS=1` selects real GPUI's headless backend for lifecycle work, but
that backend cannot open a platform window.

## Precompiled release flow

A fork version tag `v0.2.0-carascan.N` builds every variant through
`.github/workflows/precompiled-nif.yml`: `vanilla`, `gpui-component`,
`vanilla-inspect` and `gpui-component-inspect` for each target, named by the
RustlerPrecompiled variant suffix (`--vanilla`, ...). Checksums cover compressed
`.tar.gz` bytes. A manual run (`dry_run`, the default) builds and checks the same
archives and keeps them as workflow artifacts, without attesting or publishing anything:

```bash
gh workflow run precompiled-nif.yml -R GenericJam/gpui --ref BRANCH -f dry_run=true
```

### Fork releases

The fork's coordinated version is the upstream release it is based on, then
`-carascan.N` (`0.2.0-carascan.1`), in the umbrella's and each app's `mix.exs`.
`GPUI.Native.NIF` downloads from `https://github.com/GenericJam/gpui/releases/download/v<version>`.
To publish one:

1. on `carascan`, set the version (raise `N` past the last tag) in `mix.exs` and
   `apps/*/mix.exs`, rename `CHANGELOG.md`'s `## Unreleased` to `## <version>` (the
   release notes), commit and push;
2. tag that commit and push the tag:
   `git tag v<version> && git push origin v<version>`. The workflow checks the tag names
   the version, builds, attests and publishes the 12 variant archives and the 3 default
   (vanilla) ones on the release, then generates `checksum-Elixir.GPUI.Native.NIF.exs`
   (`mix rustler_precompiled.download GPUI.Native.NIF --all --print`, from the
   published bytes) and `native-sources.sha256` (`mix gpui.release.native_sources
   --write`, the tagged sources) and attaches them to the release;
3. wait for the run's checksum job to succeed (the release then lists both files), then
   commit them to `carascan` in a follow-up commit, not tagged, and push it:

   ```bash
   gh release download v<version> -R GenericJam/gpui -D apps/gpui_native --clobber \
     -p checksum-Elixir.GPUI.Native.NIF.exs -p native-sources.sha256
   git add apps/gpui_native/checksum-Elixir.GPUI.Native.NIF.exs apps/gpui_native/native-sources.sha256
   git commit -m "Checksums for v<version>"
   git push origin carascan
   ```

Dependencies on the `carascan` branch, or on that commit or a later one, load the
precompiled NIFs until the native sources change again. A dependency pinned to the tag
itself (`tag: "v<version>"`) always builds from source: the tagged commit predates its
checksums. A tag is never moved or recreated: a broken release is abandoned for the
next `N`.

Upstream's release checks apply before tagging too:

1. `mix ci` from the umbrella root;
2. native desktop ExUnit under Xvfb/Lavapipe on Linux;
3. `RUST_FONTCONFIG_DLOPEN=1 mix gpui.release.check`;

and after the checksums are committed, a clean consumer with Cargo and Rust absent from
`PATH` (`mix gpui.test.precompiled --host vanilla`). The fork publishes no Hex packages.

The packages use one coordinated version and exact sibling requirements. Package
versions remain distinct from versioned presentation contracts such as `paint@1`.

## Release validation

Release validation verifies all three Hex package contents independently,
documentation, dependency audits, RustQ freshness, source-build fallback,
native host artifacts, and a no-Rust precompiled consumer. Linux GNU artifacts
retain the `GLIBC_2.35` ceiling.

Zed's Apache-licensed `sum_tree` uses only the `ztracing::instrument` surface,
but Zed declares its tracing facade as GPL-3. GPUI patches that facade with
`apps/gpui_native/native/compat/ztracing`, which re-exports the upstream
MIT/Apache `tracing` API. `gpui-component` is Apache-2.0.

Native E2E remains a separate evidence layer. Release claims cover only
platforms validated with real windows and interaction.
