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

On a supported precompiled target, compilation proceeds as follows:

1. Mix resolves `gpui_native` and its exact matching `gpui` release.
2. `gpui` compiles the generated backend-neutral `GPUI.Native` facade.
3. `gpui_native` reads the configured host at compile time.
4. `RustlerPrecompiled` selects the host variant, NIF ABI, and target triple.
5. It downloads the release archive, verifies its compressed SHA-256 against
   `checksum-Elixir.GPUI.Native.NIF.exs`, extracts it, and loads the NIF.
6. No RustQ, Cargo, Rust compiler, Node runtime, or source checkout is required.

RustQ runs only in the source umbrella. Its generated Rust decoders and Elixir
stubs/facade are committed before release.

## Development and production builds

A source build for any `MIX_ENV` except `prod` and `release` adds the `inspect` cargo
feature: window capture for `GPUI.Inspector.screenshot/3`, which needs gpui's
test-support features (they make gpui draw every change as it happens and track entity
leaks). It is written to its own `priv/native/gpui_nif_<host>-inspect` library, so
development and production builds don't overwrite each other. Production builds,
releases and the precompiled archives leave the feature out. See the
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

While the app runs, GPUI puts its icon (`priv/branding/icon.png`) on the windows. What
the operating system shows before that (the executable in Explorer, the app bundle in
Finder, the launcher entry on Linux) comes from files the package carries.
`mix gpui.icon --platforms` makes them from the same master into
`priv/branding/generated/` (see
[Identity and icon](../getting-started/first-application.md#identity-and-icon)). They are
in `priv`, so a release has them too, under `lib/<app>-<vsn>/priv/branding/generated/`.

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

The coordinated package tag `vVERSION` builds both host variants through
`.github/workflows/precompiled-nif.yml`. Release archives include the host in
the RustlerPrecompiled variant suffix: `--vanilla` or `--gpui-component`.
Checksums cover compressed `.tar.gz` bytes.

The release sequence is:

1. run `mix ci` from the umbrella root;
2. run native desktop ExUnit under Xvfb/Lavapipe on Linux;
3. run `RUST_FONTCONFIG_DLOPEN=1 mix gpui.release.check`;
4. tag the coordinated release and build both native hosts;
5. attest and publish the GitHub release archives;
6. generate `apps/gpui_native/checksum-Elixir.GPUI.Native.NIF.exs` from the
   published bytes;
7. validate a clean consumer with Cargo and Rust absent from `PATH`;
8. publish `gpui`, then `gpui_components`, then `gpui_native` to Hex.

The public packages initially use one coordinated version and exact sibling
requirements. Package versions remain distinct from versioned presentation
contracts such as `paint@1`.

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
