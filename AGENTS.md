# VibeKit quality gate

## Development

```sh
mix deps.get
mix ci
```

## Conventions

- Use `mix ci` for the full development validation suite before finishing changes.
- Before pushing to `carascan` (or a PR), run locally what CI runs, so CI only confirms:
  - macOS: `mix ci`, `mix gpui.test.native`, `mix gpui.test.e2e`, and
    `mix gpui.test.packages` when packaging changed.
  - Linux, in a container with the CI packages (Xvfb, Lavapipe, `inotify-tools`):
    `MIX_ENV=test mix ci`, `mix gpui.test.mode_switch` and `mix gpui.test.e2e`. Linux CI
    is x86_64; an aarch64 container also catches lints that differ by `c_char` signedness.
  - Windows can't be checked from macOS or Linux here: Windows CI on the push is the check.
- Run `mix gpui.test.packages` for package-boundary changes. Before publishing,
  run `mix ci` and `mix gpui.release.check`; the release check includes clean
  package consumers, documentation, dependency audits, and license checks.
- For Phoenix/web apps, keep Phoenix's generated guidance, but treat this VibeKit section as the final quality gate.
- For non-web Elixir projects, VibeKit is the default project baseline.
- Keep changes small, tested, and formatted.
- Design reference: the owner also maintains mob (`mob`, `mob_dev`). For design and
  type-system choices (conventions, asset locations, Mix task shape and flags, options,
  structs, output), follow what mob does and say so in the change, noting any
  deliberate difference. Example: `priv/branding/icon.png` and `mix gpui.icon --source`
  mirror mob's `icon_source.png` and `mix mob.icon --source`; `mix gpui.doctor` follows
  `mix mob.doctor`.

## Test structure

- Put focused unit tests in `test/gpui/` and cross-process or transport tests in
  `test/integration/`.
- Put real platform-window and operating-system interaction tests in `test/e2e/`.
  Keep environment orchestration in Mix tasks and reusable drivers in
  `test/support/`; examples are documentation, not test runners.
- Run native E2E coverage as ordinary ExUnit under Xvfb/Lavapipe:
  `MIX_ENV=e2e xvfb-run -a dbus-run-session -- mix test --only e2e test/e2e`.
  It must not require a desktop environment or window manager.
- Assert behavior and generated output. Do not enforce architecture with source
  greps or policy-shaped ExUnit tests; use Reach, Credo, ExDNA, or schema-driven
  behavioral coverage.

## Test synchronization and presentation

- Keep public consumer helpers under `GPUI.Test`; repository-only fixtures and
  desktop drivers belong under `GPUI.TestSupport`. Do not add `GPUITest` modules.

- Use the existing `GPUI.Test, native: ...` harness for control events, layout,
  reconciliation, focus, keyboard behavior, and deterministic animation timing. Assert
  roles, names, states and focus with `accessible/2` / `aria_snapshot/2` (the real
  AccessKit tree).
  Extend its generic commands rather than introducing a parallel test framework.
- Reserve desktop E2E for OS input delivery, native window lifecycle/chrome,
  platform integration, and representative visual captures.
- Import test actions and alias domain modules/structs. Assert native events with
  ordinary ExUnit `assert_receive`; use committed update snapshots when testing
  runtime subscriptions. Subscribe before actions and correlate the source.
- Perform actions once, outside wait/retry loops. Prefer completion messages to
  sleeps or repeated snapshot assertions. Use `advance/2` for native animation
  time. Driver input pacing and bounded OS discovery are distinct from waiting
  for application state.
- Keep visual fixtures readable: visible labels/values, explicit themes, matching
  surfaces, distinguishable selected/disabled/focus states, and adequate spacing.
  Name intentional clipping or low-contrast regression fixtures explicitly.

## Driving a running app

- To check a UI change in a real window, drive it with the inspector, not by asking a
  person: run `mix gpui.server` (MCP endpoint; `apps/gpui_dev/README.md`) or start the
  app with `GPUI_INSPECT=1` and use `mix gpui.inspect` (`apps/gpui/guides/testing/inspector.md`).
- In an app's own repository (GPUI as a dependency): give its `mix.exs` the
  `gpui.inspect` alias from the inspector guide ("From a terminal"), or each
  `mix gpui.inspect` after a change to a GPUI path dependency first rebuilds GPUI and its
  NIF (minutes; the build's output on stdout breaks `| jq` and `| head`). `gpui.smoke`,
  `gpui.monkey`, `gpui.record` and `gpui.server` come from `gpui_dev`: add
  `{:gpui_dev, path: "../gpui/apps/gpui_dev", only: :dev, runtime: false}` to run them
  in the app's directory, else run them from the GPUI checkout (`mix gpui.smoke
  APP/smoke --cwd APP`, `mix gpui.monkey APP`).
- Run apps headless unless the user wants to watch: `launch` with `headless: true`,
  `mix gpui.smoke --headless`, or `GPUI_HEADLESS=1` (or `config :gpui, headless: true`)
  keeps the app's windows off the screen while you drive it. They are real windows that
  are never shown or activated and never get the system's mouse or keyboard (no Dock
  icon on macOS); every inspector command, screenshots included, works as with visible
  ones. URLs and files the app opens or reveals with the system open nothing: `opened`
  lists them (`--clear` forgets them), and notifications aren't posted. `activate` makes
  a window the app's active one without bringing it forward, unanswered file dialogs
  read as cancelled, and the clipboard is the process's own. macOS, Linux X11/Wayland
  and Windows; `capabilities` says `headless: true`.
- The loop: `aria_snapshot` to see the window (lines carry `#id`s usable as targets),
  act with a selector (`{"role": "button", "name": "Save"}`), `expect` the outcome,
  `screenshot` when a picture helps. Actions auto-wait for their target (present,
  visible, unmoved across frames, enabled, not covered); never sleep before them.
- An action's `effect.verdict` of `no effect: nothing handled` is a finding, not
  noise: wrong target, disabled control or missing handler.
- Animations and the blinking caret make captures differ: `clock finish` (finite
  animations at their end, spinners at their start, caret hidden) before a screenshot
  you compare, `clock pause` / `clock advance MS` to look at an animation frame by frame
  (one that starts while paused starts at the paused time), `clock resume` when done.
  The clock is the app's, for every window.
- Check bigger text, dark mode and copy/paste with the inspector, not the computer's
  settings: `text_scale 1.5` acts as the user raising the system text size (an app with
  `ui_scale: :system` lays out again and hears `{:ui_scale, 1.5}`; any other app ignores
  it, and the result's `note` says so; `text_scale system`
  ends it), `ui_scale N` sets the app's own scale, `appearance dark|light` makes the
  windows report that appearance as a system switch would (`appearance system` ends
  it), `clipboard set TEXT` before the app pastes and `clipboard` after it copies.
  Text size and appearance are the app's, for every window.
- Queue `file_chooser` answers before the action that opens a file dialog; with none
  queued the OS dialog opens and only a person can close it. An answer no dialog used
  stays queued for the next one: `file_chooser {"clear": true}` drops them. `menu`
  chooses menu items.
- Test dropping files onto the app with `drop_files {"target": ..., "paths": [...]}`,
  not by asking a person to drag them from the file manager: the window gets the drag
  the OS would deliver (enter with the paths, moves, drop; `cancel: true` leaves
  instead). The paths must exist. Its `outcome` names the drop target that took them,
  or why none did.
- Test text an input method composes (Japanese, Chinese or Korean input, accents typed
  with dead keys) with `compose`, not a system IME: `compose {"target": ..., "text":
  "にほん"}` shows it marked, `"commit": true` (with the candidate's `text`, or without
  to keep the marked text) ends it, `"cancel": true` removes it, `"dead_keys": true`
  types `"´e"` as é. Marked text is in the field's `value`; `phx-change` comes only with
  the commit, as in a browser.
- Zoom and pan a `UI.pan_zoom` (a scanned page, an image) as a trackpad does: `pinch
  {"target": ..., "factor": 2}` (aim at `[x, y]` to zoom around it), `scroll` to pan,
  `scroll` with `"modifiers": ["primary"]` for Ctrl/Cmd + wheel, `dblclick` to toggle
  fitted/actual size. `find` reports its view as `pan_zoom` and its zoom as `value`.
- Drive gestures as the platform delivers them, not by asking a person: `swipe
  {"target": ..., "direction": "up"}` (two fingers on a trackpad; the content follows
  them), `long_press {"target": ..., "duration": 800}` (press, hold, release) and `touch
  {"target": ...}` (a finger tap, a click; with `"by": [0, -200]` a pan). GPUI has no
  rotate event and no touch long press; say so rather than faking one.
- Test window states with the inspector: `minimize` / `restore`, `maximize` /
  `unmaximize`, `fullscreen` (`{"exit": true}` leaves), `move_window {"x", "y"}` or
  `{"display": ID}` (ids from `displays`); each waits for the window system and returns
  the state `windows` also reports (`minimized`, `maximized`, `fullscreen`, `display`),
  and views hear `handle_window_event(:state, ...)`. `display_scale 2` acts as moving the
  windows to a 200 % display (the OS setting is never touched; `display_scale system`
  ends it). Headless windows simulate the states; on Linux X11 they need a window manager,
  and Wayland can't report minimized or move windows.
- Scroll a `<scroll>` with `scroll {"target": ..., "dy": 300}`: it fails if the area
  could move that way and didn't, and its `scrolled` gives the new `offset` and `max`. `find`
  reports a scroll area's `scroll` (`offset`, `max`, the scrollbar `thumb` to `drag`);
  `scroll_to` brings an element into view.
- Hover, press and focus styles (`hover:`, `active:`, `focus-visible:`, `group-hover:`
  ...) are native; check them with `hover` / Tab / `down` (held until `up`), then `expect
  {"interaction": "hover"}` (or `active`, `focus-visible`, a list) and `find`'s
  `states` and `visible` (a `group-hover:visible` child reads `visible: false` until
  its group is hovered), plus a screenshot when the colour itself matters.
- Use `eval` to put test data in place through the app's own functions (`--timeout MS`
  stops code that hasn't returned by then). Point apps at scratch data and export folders
  through `launch`'s `env`: inputs change real data.
- Fake an app's outside dependencies (device links, HTTP APIs, helper ports) with
  `GPUI.Stub` (`apps/gpui/guides/testing/stubs.md`) instead of ad-hoc `eval`: `stub
  {"name": ..., "with": ...}` activates a registered fake, `stub {"name": ..., "emit":
  ..., "args": ...}` sends events into its sink, `stubs` reads status and calls (each
  action's `effect.stub_calls` shows calls made during it), `expect {"stub": {"name",
  "called", "times"}}` asserts calls, and `GPUI_STUBS` in `launch`'s `env` activates
  fakes from boot. `stub` steps replay in flows, and `Flow.run` resets all stubs before
  and after each flow. For Req HTTP clients, use `GPUI.Stub.Req` (optional `:req` dep).
- For "is it slow / does it leak": `perf {"mark": "warm"}` after warming the app up,
  act, then `perf {"since": "warm"}` (each window's frames with avg/p95/max build-and-paint
  ms and slow frames; BEAM and resident memory growth). Pin it in a smoke flow with
  `expect {"perf": {"since": "warm", "max_frame_ms": ..., "memory_growth_mb": ...}}`.
  Trace steps record the same per step.
- When a launched app dies, read `output`: its `crash` gives the exit status or signal,
  the native panic or fatal signal with thread and backtrace, the crash report file, the
  OS crash report (macOS) or `coredumpctl` hint (Linux), and the last step of a trace it
  was recording. `trace_start {"video": true}` adds `video.png` (the window, as an
  animated PNG) to a trace when the steps' screenshots aren't enough to see what happened.
- Record a trace while exploring or reproducing a bug: `trace_start`, drive the app,
  `trace_stop`. Its `index.html` shows every step with before/after screenshots and
  errors; its `flow.json` replays the actions and expects that succeeded (an `eval` that
  put test data in place only with `trace_start {"keep_eval": true}`; `trace_stop`'s
  `notes` say what was left out and which targets use ids that look generated). Save a flow
  that covers a fix or feature under the app's `smoke/` as a regression test, run it
  with `run_flow`, and run them all with `mix gpui.smoke` (launches the app, replays
  every flow, fails naming the failing step or a health problem; `--headless`,
  `--junit`; `--jobs N` runs them on N headless instances, each with its own data
  directories; a step still running after `--step-timeout`, default 60 s, fails its
  flow). Failed flows keep their trace under `_build/gpui_smoke/<flow>-<hash>/`.
- When a person shows how to reproduce something, have them record it instead of
  describing it: `mix gpui.record --out smoke/<name>.json` (visible window; or
  `record_start` / `record_stop` on a running app) writes their clicks and typing as a
  flow with `#id` targets; add the `expect` steps and keep it.
- To see what testing never touched, read the coverage summary `mix gpui.smoke` and
  `mix gpui.monkey` print (and their `coverage.json`), or `coverage start` / `coverage`
  while exploring: handlers never reached, elements never acted on, views never rendered.
- After a UI change, `mix gpui.monkey APP_DIR --duration 2m` throws random input at the
  app headless and stops at the first logged error, crash, dead process or hung
  command, printing the seed and failing step and writing a trace and a `flow.json`
  that replays it (`mix gpui.smoke <flow> --headless`). `--exclude` destructive buttons;
  `--setup FLOW.json` replays a flow first on each instance (`eval` steps that put test
  data in place), so it explores populated screens rather than empty ones.
- Add a screenshot expectation (`expect {"screenshot": "<name>"}`, optionally with a
  `target`) to a smoke flow when a change is about how something looks (layout,
  styling, theme, a visual bug), not for state a text or value `expect` already pins.
  Mask what varies between runs (`"mask": [...]`); animations are finished and the
  caret hidden by default. Baselines are per platform,
  `test/screenshots/<name>-<darwin|linux|windows>.png` in the app (`@2x` before `.png`
  for a 2× display), committed with the
  change: the first run writes a missing one and fails, so look at it and run again.
  After an intended visual change rerun with `mix gpui.smoke --update-screenshots` (or
  `update: true`), look at the rewritten images and commit them; a mismatch's
  expected/actual/diff images are in the failed flow's trace. Only the current
  platform's baseline can be made locally; leave the others to that platform's run.
- `reload` recompiles and loads Elixir changes, the app's and its path dependencies'
  (GPUI itself). After a native (Rust) change it compiles nothing and answers
  `restart_required: true`: `restart` the app.
- Run `a11y_audit` after a UI change and fix what it finds (each finding names its rule,
  the element and the fix); add `expect {"a11y": {"max": 0}}` to the app's smoke flow so
  new findings fail it. For keyboard behaviour check `tab_order` (or `expect tab_order`);
  for what a screen reader announces, `announcements --clear`, act, then `expect
  announced`. These read the accessibility model screen readers get, not a screen reader:
  phrasing, reading order and screen reader navigation still need a person with
  VoiceOver, NVDA or Orca.
- Window capture (`screenshot`, the dashboard's live view) exists only in development
  builds of the NIF: `GPUI.Native.NIF` adds the `inspect` cargo feature (gpui's
  test-support) for any `MIX_ENV` except `prod`/`release`, into a separate
  `priv/native/*-inspect` library.

## Local environment

- `rust-toolchain.toml` pins the toolchain CI uses. A `RUSTUP_TOOLCHAIN` set in the
  shell overrides it, and a newer clippy can report lints CI won't; keep both clean.
- The macOS desktop E2E suite (`mix gpui.test.e2e`) drives the real mouse and keyboard:
  the app hosting the shell needs Accessibility and Screen Recording permission
  (System Settings › Privacy & Security). The suite says which one is missing.
- The Linux desktop suite runs under Xvfb with Lavapipe (see Test structure); a
  container with the CI packages works on macOS hosts. Its dev-reload tests need
  `inotify-tools`.
- `mix gpui.doctor` checks the Rust and platform build tools, line endings, the NIF
  built in `_build` and an app's identity and icon, printing a fix for each problem.
  Run it first when a build or an app fails.

## Windows

- From Git Bash, run Mix as `mix.bat`: plain `mix` runs the Unix script and fails with
  `syntax error: unexpected end of file`. mise is optional; with it, `mise exec --
  mix.bat …`.
- Quote `#ids` in shell arguments (`'#save'`): an unquoted `#` starts a comment.
- `.gitattributes` keeps files LF in the working tree. A checkout made with
  `core.autocrlf=true` before it existed keeps CRLF files, which `mix format
  --check-formatted` and `mix rustq.check` report as changed. Check the files out
  again once, after committing or stashing changes:
  `git rm --cached -r . -q && git reset --hard`.
- Building the NIF needs Rust's MSVC toolchain and Visual Studio 2022 Build Tools with
  the "Desktop development with C++" workload (`apps/gpui/guides/deployment/native-builds.md`).
  `mix gpui.doctor` says what's missing.

## Precompiled release invariants

- Fork releases are tagged `v<upstream version>-carascan.N`, the coordinated version in
  every `mix.exs`; `GPUI.Native.NIF` downloads them from GenericJam/gpui releases. Steps:
  `apps/gpui/guides/deployment/native-builds.md`, "Fork releases".
- A release tag is immutable. Never delete, recreate, move, or force-push a
  release tag.
- The tag points to the validated release source commit before generated
  RustlerPrecompiled checksums are committed.
- The tagged workflow builds and publishes every variant: `vanilla`,
  `gpui-component` and their `-inspect` development builds.
- Generate `checksum-Elixir.GPUI.Native.NIF.exs` only after the tagged archives
  have been published successfully.
- Once the tag run's checksum job has succeeded, commit the checksum manifest and
  `native-sources.sha256` (both release assets) as a follow-up commit on `carascan` and
  push it. Do not retag that commit; it does not need a release tag (consumers pinned to
  the tag build from source). Precompiled NIFs load only while the native sources match
  that digest.
- Generate the manifest with the official
  `mix rustler_precompiled.download GPUI.Native.NIF --all --print` flow. If that
  command fails, stop and fix the package compilation or metadata path; do not
  introduce an ad hoc checksum format or generator.
- Run precompiled consumer validation on a runner matching the published target.
  The current archives target x86-64 Linux GNU, so macOS cannot prove the
  no-Cargo loading path and may legitimately select source fallback.
- Publish `gpui_native` from the checksum-bearing follow-up commit while keeping
  the same package version as the immutable tagged artifacts.
- If tagged artifacts, checksums, or release metadata are wrong, abandon that
  release version and prepare the next release candidate or patch version.
  Never repair a published release by moving its tag.
- Before publishing `gpui_native`, run both no-Cargo consumer checks on Linux:
  `mix gpui.test.precompiled --host vanilla` and
  `mix gpui.test.precompiled --host gpui_component`.
- Publish coordinated Hex packages in dependency order: `gpui`, then
  `gpui_components`, then `gpui_native`, then `gpui_dev`.
- `mix hex.build`/`mix hex.publish` in `apps/gpui_native` copy the workspace
  `Cargo.lock` into `native/` first (it is git-ignored there). It pins Zed for source
  builds: the manifests and gpui-component name Zed without a revision, and Cargo
  can't patch a git source to the same repository, so the lockfile is the pin.
