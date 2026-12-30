# Changelog

## Unreleased

### Fixed

- Source reload in development (`mix gpui.dev`) ignores a file whose name isn't valid
  UTF-8 in a folder it watches. A change to one stopped the watcher. (#146)
- Space and Enter on a focused radio of a `UI.radio_group` no longer also run a window
  command on that plain key, and typing in a `<text_surface>` runs no plain-key command.
  (#141)
- A view callback that takes more than 5 seconds holds up the UI until it returns. It
  stopped the runtime, closing every window and losing their state. (#148)
- An error in `handle_window_event/3` is logged and leaves the window open with its state,
  as in the other view callbacks. It stopped the runtime. (#148)
- Text fields in list, table and tree rows other than the first can be typed in. Each
  frame dropped them, and the state of the other native controls in those rows. (#138)
- After a dialog closes with no earlier focus to give back (the app opened it, without a
  trigger), Tab moves to the window's first control again. (#139)
- A screen reader's click on a list, table or tree item selects it, also with a control at
  its middle: it pressed that control. (#139)
- Keys pressed on a control in an item are the control's: Enter and Space sent the
  selected item's `phx-change` again, and a `<text_input>` got no spaces. (#139)
- Enter and Space on a focused `UI.button`, `UI.checkbox`, `UI.select` or `UI.combobox` no
  longer also run a window command on that plain key. Typing in a field in a list, table,
  tree or virtual collection item runs no plain-key command either, `priority: :window`
  included. (#139)
- An injected Enter (inspector, native tests) types no line break into a `<text_input>`.
  (#139)
- On Linux X11 with a scaled display (`Xft.dpi` above 96), a window opens with its
  `min_size` in the display's pixels. The hint was written in points, so at 200% the user
  could shrink the window to half its minimum. The inspector's `display_scale` rescales it
  too. (#133)
- Masked inputs (`UI.input masked={true}`) no longer expose their text through the
  inspector, MCP server, action results (`fill`/`type`/`compose`, including
  `effect.stub_calls` arguments), handled `events`, callback failure stacktraces,
  clipboard copy/cut (both shortcuts and context menu do nothing), traces
  (`trace.jsonl`, `index.html`, `flow.json`, including nested `secrets` maps), failure
  reports, recorded flows (including Option/AltGr, dead-key, and Shift combinations), or
  generated ExUnit tests, while keeping the real value in the app, `GPUI.Runtime.events/1`,
  and subscribers without leaking internal flags to `handle_event/3`. Masking checks fail
  closed when targets cannot be resolved. Recorded masked inputs emit secret placeholder
  steps that raise on replay unless supplied via `secrets: %{"element-id" => value}`
  (`--secret FIELD` reading `GPUI_SECRET_<FIELD>`, or `--secret FIELD=VALUE`, in
  `mix gpui.smoke` and `mix gpui.inspect run_flow`). (#127)
- Open and nested dialogs now use native per-dialog layers and absolute tree positions,
  publish whole-window frames together, exclude stale-generation animating-out dialogs,
  clear dropped dialog input values, and derive modal state and `Inspector.dialogs/2`
  from laid-out dialogs rather than template `open` attributes. (#127)
- Element IDs and input keys no longer depend on inspector tree positions, and virtual
  lists, trees, data tables, and variable collections prune only their own exact removed
  input keys (never sibling collections sharing an id prefix); closing a window clears
  its stored input values and focus handles. (#127)

### Added

- Classes `tabular-nums` (digits of one width, inherited, also in rich text and inputs),
  `normal-nums`, and `shadow-none` (a `UI.input` or `UI.Overlay.dialog` without its
  shadow). (#144)
- `scrollbar="always"` on `<scroll>`, `UI.virtual_list` and `UI.data_table`: a scrollbar
  over the content while it overflows, in the theme's `scrollbar_thumb` colour, taking no
  room. The scrollbar `<scroll>` shows by default takes a `scrollbar_thumb` the app gives,
  too. (#144)
- `UI.data_table`: `cell_padding`, `sort_arrow="icon"` (a small drawn arrow of its own),
  theme colours `table_head_border` and `table_selected_border`, and a border colour in a
  row's class is the colour of the line under it. Columns may be 24 points narrow (40
  before). (#144)
- `theme_colors` display option: the app's own component theme colours for light and dark
  (`display_opts: [theme: :light, theme_colors: %{light: %{primary: 0x0F766E}, dark:
  %{...}}]`), applied at the start and by `GPUI.Display.Native.set_theme/2`, open windows
  included. Hover and pressed shades follow the colours given; `UI.data_table` takes its
  header, line and selected row colours (`table_head`, `table_row_border`,
  `table_selected`, ...), and select options and menu items the popover's text colour. An
  unknown name or a value outside `0..0xFFFFFF` is an error
  naming it. `overlay_opacity` (0.0 to 1.0, by mode) sets how much the layer behind a
  dialog hides. The names are in the layout, styling and presentation guide, under
  "Themes". (#136)
- `position="center"` on `UI.Overlay.dialog`: in the middle of the window and always
  inside it, also when the window or the dialog's content changes size. The default,
  `"top"`, is where dialogs opened before. (#136)
- `phx-activate` on `UI.virtual_list`, `UI.data_table` and `UI.tree`: the item to open, on
  Enter (once per press) and on a double-click, after its `phx-change`. A double-click on
  a tree's branch still toggles it. `GPUI.Test.activate/4` sends it in tests. (#132)
- A click on a control in a list, table or tree item (a `UI.button`, a checkbox, an input)
  no longer selects the item, nor takes the focus from the field clicked. (#132)
- `phx-confirm` on `UI.Overlay.dialog`: Enter while the dialog itself has the focus, as
  when it opens or after a click on its title, its padding or a button that leaves it
  open. Enter on a focused control in a dialog now reaches that control (a focused button
  did nothing). (#132)
- Shortcuts take the function keys `f1` through `f12`. (#132)
- Optional small application icon `priv/branding/icon-small.png` (#76): every icon size
  of 32 px and below uses the small icon (scaled from it if its pixel size differs),
  and sizes above 32 px use the master `priv/branding/icon.png`, both at runtime
  (window/taskbar icons) and in `mix gpui.icon --platforms` (Windows `.ico` 16/24/32,
  Linux hicolor 16/32, macOS `.icns` `icp4`/`icp5`/`ic11` at 16 and 32 px; `icp6`/`ic12`
  at 64 px and larger come from the master). Adds `GPUI.Application.Icon.small_source` /
  `small_file/2`, `mix gpui.icon --small-source PATH` (square PNG, at least 32×32),
  check-mode and `mix gpui.doctor` reporting when present, and keeps output identical
  when absent.

- Stubbing outside dependencies for agent tests and flows (#60): `GPUI.Stub` provides
  named fakes (`use GPUI.Stub, name:, doc:`), a call seam macro `GPUI.Stub.call/4` that
  compiles directly to `real_fun.()` when `config :gpui, stubs: false` (default in
  `:prod`), event sinks (`GPUI.Stub.sink/2`), an ETS-backed registry child
  (`{GPUI.Stub, fakes: [...]}`) active only with `GPUI_INSPECT=1`, per-stub servers with
  re-entry protection (`GPUI.Stub.ReentryError`), a 200-entry call log per stub, and
  boot-time activation via `GPUI_STUBS`. The inspector endpoint, MCP server (`mix
  gpui.server`), `GPUI.Inspector`, and `mix gpui.inspect` gain `stub`, `stubs`,
  `effect.stub_calls`, and retrying `expect {"stub": {"name", "called", "times"}}`.
  `Flow.replayable?` keeps `stub` (and `stubs` with `clear`), `Flow.run` resets all stubs
  before and after each flow, and traces, the recorder, and `Flow.Codegen.to_exunit`
  handle stub steps. `GPUI.Test.stub/3` and `GPUI.Test.stub_calls/2` bring the same
  fakes to ExUnit tests, and optional `GPUI.Stub.Req` (when `:req` is loaded) answers
  HTTP requests through `Req.Test`. Guide: `guides/testing/stubs.md`.
- `trace_start {"keep_eval": true}` (`mix gpui.inspect trace_start --keep-eval`,
  `keep_eval: true` to `GPUI.Inspector.Trace.start/2`) keeps the `eval` steps that
  succeeded in the trace's `flow.json`, for an `eval` that puts test data in place
  (#67). `trace_stop` (and `Trace.stop/1`) reports `notes`: how many `eval` steps the
  flow left out and which, and each target by an id that looks generated
  (`GPUI.Inspector.Locator.generated_id?/1`: `draft-9f3c51d0…`, a UUID, long digit or
  random letter-and-digit runs), with the element's role and name (or text, or their
  `nth`) to use instead if the id changes between runs. Targets are kept as sent.
- `trace_start {"stable_targets": true}` (`--stable-targets`) writes those suggested
  targets into `flow.json` in place of generated-looking ids (not for a `count`
  assertion the suggestion wouldn't match alike), and `record_start {"stable_targets":
  true}` (`--stable-targets`, `stable_targets: true` to `GPUI.Inspector.record_start/2`)
  records them instead of such ids, for an app whose ids change between runs (#67).
- A `drag` whose target is out of view in the scrollable area that also holds its source
  presses on the source and, with the button held, turns the wheel over the area until
  the target shows, then drops there, as a person does; it reports the area's `scrolled`
  offset (#68). Before, scrolling the target into view first scrolled the source away
  and the drag reported `no drag started from grip-1 (no item_drag_start event)`.
- Coverage says where each event never handled is bound (#86): `~GPUI` records every
  `phx-*` attribute given a literal event name with its file and line when it compiles
  (`GPUI.Template.bindings/1`), so a report's `never_handled` entries carry `file`,
  `line` and `locations`, its summary line names `event (file:line)`, and an event bound
  only in a branch that never rendered counts as bound (`rendered: false`). Names built
  at runtime are still read from the rendered trees. A trace's `index.html` opens with a
  Coverage section: per view, the bound events handled, those never handled with where
  they're bound, the elements never acted on, and a link to `coverage.json`.
- Coverage of a run: what a smoke run, a monkey run, a trace or an agent exploring by
  hand exercised and what it never touched (#61). Per window root view, the `phx-*`
  events its rendered templates bound against those its handlers ran, the elements with
  handlers never acted on, and the app's view modules never rendered; with `cover: true`
  also the lines of the app's compiled modules that ran (Erlang's `:cover`). The
  inspector's `coverage` command (`mix gpui.inspect coverage start|stop [NAME]`, the
  `coverage` MCP tool) starts, reports and stops named collections; every trace writes
  `coverage.json`; `mix gpui.smoke` writes `ARTIFACTS/coverage.json` for the whole run
  (an instance restarted after a crash included) and `mix gpui.monkey` prints the
  summary line (both take `--cover`). Covered modules stay cover-compiled until the app
  stops, so ending a collection never kills the app's processes, and collections with
  `cover` run side by side (#96).
- Add `mix gpui.gen.flow_test FLOW.json` (in `gpui_dev`) and
  `GPUI.Inspector.Flow.Codegen.to_exunit/2`: a recorded flow becomes an ExUnit test that
  starts the app as a supervised runtime and drives the same steps through
  `GPUI.Inspector`, with the flow's targets as the same locators and each `expect` kept
  as an `assert` (#59). `--app`, `--args`, `--module` and `--out` (default
  `test/e2e/<flow>_test.exs`) choose what it starts and writes. The recorder's input
  method `compose` steps (#56) become `GPUI.Inspector.compose/4` calls, and gestures
  (`swipe`, `long_press`, `touch`, #58) and window states (`minimize`, `restore`,
  `maximize`, `unmaximize`, `fullscreen`, `move_window`, #57) their calls (#100). A step
  that changes or checks the app but has no call fails the export naming it, instead of
  becoming a comment the test skips.
- Window states for the inspector (#57): `minimize`, `restore`, `maximize`,
  `unmaximize`, `fullscreen` (enter or leave) and `move_window` (to screen points, or
  onto another display) go through the platform window and wait for the window system
  to report the change; `windows` reports each window's `minimized`, `maximized`,
  `fullscreen` and `display`, and `displays` lists the displays. `display_scale`
  simulates the displays' scale factor (DPI) as the platform would report another, without
  touching the OS setting. Views exporting `handle_window_event/3` hear `:state` when a
  window's state changes. Headless windows simulate the states. On the endpoint,
  `mix gpui.inspect` and `mix gpui.server`'s tools.
- Gestures beyond pinch for the inspector (#58): `swipe` (a two-finger trackpad scroll
  gesture), `long_press` (press, hold, release) and `touch` (a finger on a touch screen:
  a tap, or a pan), dispatched through GPUI as the platforms deliver them. The recorder
  writes a held press as `long_press` and touches as `touch`. Rotate isn't possible: GPUI
  has no rotation event.
- `os_a11y` (`GPUI.Inspector.os_a11y/2`, `mix gpui.inspect os_a11y`): reads a window's
  accessibility tree as the operating system exposes it to screen readers and compares
  it with `aria_snapshot`. It reports nodes missing or extra on either side, and role,
  name, description, value, state and live differences, reading order and keyboard
  focus (#62).
  - On Windows it reads UI Automation, through a UI Automation client in the NIF; visible
    and headless windows both work. The tree format and the comparison
    (`GPUI.Inspector.OSA11y`) are platform-neutral.
  - On macOS it reads NSAccessibility inside the app, the tree AccessKit's adapter
    hands VoiceOver, with no Accessibility permission needed; visible and headless
    windows both work. `GPUI.Inspector.OSA11y.AX` names AX roles as VoiceOver presents
    them. AccessKit's macOS adapter exposes no expanded state and no live setting.
  - On Linux it reads AT-SPI over D-Bus (`src/os_accessibility_linux.rs`,
    `GPUI.Inspector.OSA11y.ATSPI`), using `zbus` and `atspi-proxies` (the versions
    `accesskit_unix` already brings in) and finding the app by its D-Bus connection's
    pid. Visible and headless windows both work when the session's
    `org.a11y.Status.ScreenReaderEnabled` is on; when it is off or the accessibility bus
    isn't running, the read fails with an error explaining why (#62).
  - `mix gpui.test.e2e` now runs on Windows, with the Windows E2E tests.

### Changed

- Breaking change for anything reading `coverage.json` (#86): a view's `never_handled`
  entries are maps (`event`, `bindings`, `rendered`, `file`, `line`, `locations`) where
  they were event-name strings. `file` is relative to the directory the module was
  compiled in: in an umbrella, the app's directory (`lib/my_app/editor.ex`); for a
  script, the directory `mix run` ran in (`apps/gpui/examples/...`). Reports written before
  it still merge (`mix gpui.smoke` against an older app, mixed instances: their events
  count as rendered, with no locations) and still show in a trace's `index.html`.
- `mix gpui.release.check` runs `cargo audit` with no ignored advisories (#88): the two it
  ignored, RUSTSEC-2026-0194 and -0195 in `quick-xml`, are fixed in the locked 0.41.0.

### Fixed

- macOS desktop tests verify that the intended window is active and unobscured before
  sending OS input, and use logical window geometry during opening animations. (#118)
- `os_a11y` compares selected option labels rather than application keys and includes
  off-screen live regions without admitting CSS-hidden or unrendered content (#120).
  `<scroll>` exposes a native accessibility container and its author id, including when
  animated; macOS uses a group because its pinned adapter omits the scroll-view role.
  The ordinary `aria_snapshot` value and visibility contracts are unchanged.

- The accessibility desktop fixtures explicitly select the light component theme for
  their white surfaces (#111). The contrast regression starts after a dark-themed
  runtime and hovers the enabled button, covering the shared-theme and pointer-state
  combination that previously produced an intermittent 4.25:1 finding.
- Package documentation includes the OS accessibility comparison APIs and builds
  without hidden-module link warnings. (#116)
- `UI.input` exposes its disabled state on the outer AccessKit textbox (#119), including
  empty, multiline and masked fields. Re-enabling the control clears that state.

- The trace-video desktop regression waits for each visible counter state to be sampled
  before advancing, then checks that the encoded animation preserves those states in
  order (#112). Fast commands no longer make the test assume one frame per command;
  the recorder's fixed-rate sampling behavior is unchanged.
- `GPUI.Stub` no longer fails supervisor startup when `GPUI_STUBS` names an unregistered
  fake or when no fake modules are registered (#110): unknown or unregistered names in
  `GPUI_STUBS` log one warning naming them and are ignored (and with no fakes registered,
  malformed `GPUI_STUBS` values are warned about and ignored too), so `{GPUI.Stub,
  fakes: ...}` is harmless in `:prod` and may stay in the supervision tree in every
  environment. Explicit runtime `GPUI.Stub.enable/2` and inspector `stub` requests stay
  strict.
- Text fields expose their text to screen readers on Linux over AT-SPI (#108):
  `gpui-component`'s text input (and `gpui_nif`'s `UI.input` / `UI.input multiline`
  wrapper) now emit AccessKit `Role::TextRun` children (one per paragraph, with UTF-8
  `character_lengths` counting CRLF as a single 2-byte character) and a `TextSelection`
  for the caret or selection while accessibility is active. Masked/password inputs and
  `Role::PasswordInput` still omit their value and emit no runs. `os_a11y` on Linux
  reads the field's value over AT-SPI's `Text` interface instead of `nil`.
- An open `GPUI.UI.Overlay.dialog` is a node of its own in the inspector (#69):
  `aria_snapshot` shows `dialog "Title" #id [modal]` holding its content and its close
  button (the rest of the window takes no input while it is open), the dialog's id is a
  target (`aria_snapshot --within ID`, `find`), and the close button (×) is
  `button "Close" #<id>-close`, which `click`, `focus`, `tab_order` and `a11y_audit` name.
  `press tab` / `press shift-tab` say where focus went (`focused`). The dialog has focus
  as it opens and is a Tab stop of its own (`tab_order` names it by its id), and while it
  is open its id focuses it, not its trigger in the page behind.
- A target that names nothing suggests an element whose id was generated alike among the
  close candidates, and no longer an empty text (`close: text ""`) (#67).
- `mix gpui.smoke` names a flow sharing its name with another flow of the run by its
  name and file path, in its lines, summary and failure messages, so they are told apart
  (#67).
- The recorder's `nth` among elements sharing a role and name counts the items a virtual
  list doesn't draw, as replaying it does, so it no longer names another item.
- A `drag` whose source moves when its target is brought into view presses where the
  source is now (found by its id, unaffected by elements added before it), or fails
  saying it scrolled out of view, instead of pressing where it was (#68).
- The inspector reaches a sidebar's items out of its view (#74). `UI.sidebar` draws its
  groups in a list of its own, only those in or near its view, so items further down
  (the component gallery's `story-tree` in its default window) were in no layout and
  actions on them said nothing matches. The sidebar is now a scrollable area (its
  `scroll` `offset` and `max`; `scroll` over it reports `scrolled`), its groups and menus
  are in the layout, and an action or `scroll_to` on an item in a group it doesn't draw
  scrolls that group into view first, as for the virtual lists. A virtual collection's
  and a sidebar's `scroll` and bounds are read after the list has laid out its items in
  the frame, not before (when a scroll to an item near the end could still read past
  `max`).
- Plain text reaches screen readers (#102): each text run is an accessibility node
  (AccessKit static text: Text in UI Automation, a label in AT-SPI, static text on
  macOS) while a screen reader is connected, so headings, status lines, field labels
  and validation messages are read, as the inspector's `aria_snapshot` already showed
  them. Text a button's, heading's or status's name already says isn't read twice, and
  virtual list, tree and virtual collection items are named by their text. `os_a11y` no
  longer reports the controlled-form example's heading, field label and status line as
  `missing` from UI Automation.

## 0.2.0-carascan.1 - 2026-12-19

### Added

- Precompiled NIFs for the carascan fork (#41). Fork versions are `0.2.0-carascan.N`,
  tagged `v<version>`; the tag's `precompiled-nif.yml` run publishes `vanilla`,
  `gpui-component` and their `-inspect` development builds for x86-64 Linux, Apple
  silicon and x86-64 Windows on GenericJam/gpui's release, with the checksum manifest and
  `native-sources.sha256`. Hex and git dependencies load them (development builds the
  `-inspect` ones) and build from source for `GPUI_BUILD_FROM_SOURCE=1`, a source
  checkout (a `../gpui` path dependency), or when the release has no archive for the
  version, target and variant or the native sources changed since it. A manual run with
  `dry_run` builds the archives as workflow artifacts only. `mix gpui.doctor` reports a
  precompiled NIF as such (its release instead of a stale-build warning), and the
  inspector's `health.native.precompiled` names its release, target, variant, archive and
  checksum.
- Add the `gpui_dev` package with `mix gpui.server`: a local development server
  that agents connect to over MCP to launch, stop and restart GPUI apps, read their
  output, and drive and inspect their windows (screenshots arrive as images), plus
  a dashboard with live window views. See `apps/gpui_dev/README.md`.
- The application icon is applied to the native windows while the app runs, so an app
  started with `mix run` shows its own icon instead of `erl.exe`'s: on Windows each
  window's big and small icon at its DPI (title bar, taskbar, Alt+Tab), made again for
  a window that moves to a monitor with another scale; on X11 the window icon, open
  windows included when the icon changes; on macOS the Dock icon (not yet verified on a
  Mac). Headless windows keep the default.
- `priv/branding/` is the home of an application's branding assets. An identity
  without `icon` uses `priv/branding/icon.png` when the app has one: one square master
  PNG, 1024×1024 recommended, scaled at runtime (modelled on mob's `icon_source.png`).
  `GPUI.Application.Icon` `source` still names another PNG, or a directory of sizes.
  An icon that is missing, unreadable or can't be decoded is a logged warning, and the
  windows keep the icon they had.
- Add `mix gpui.icon [--source PATH]` (as `mix mob.icon --source`): decodes an image
  with the native decoder the running app uses (so it accepts only icons the app can
  show), checks it is square and at least 256×256 (warning below 1024×1024), and
  installs it as `priv/branding/icon.png`. It needs `gpui_native` in the project.
- Add `mix gpui.doctor` (as `mix mob.doctor`): checks the tools a source build of the
  NIF needs (`cargo`, the pinned Rust toolchain, on Windows the MSVC build tools, on
  Linux a display, libxkbcommon and fontconfig, on macOS Xcode and Metal), CRLF
  checkouts and Windows Developer Mode, the NIF libraries in `_build` and whether they
  are older than the native sources and load, and the app's `GPUI.Application` module,
  identity and `priv/branding/icon.png` (checked as `mix gpui.icon` checks it). It prints
  ✓ / ⚠ / ✗ with a fix for each problem and exits non-zero when a check fails.
- Add `mix gpui.icon --platforms [--out DIR] [--name ID]` (as `mix mob.icon` makes every
  platform's sizes from one master): makes the icons packaged builds carry from
  `priv/branding/icon.png` into `priv/branding/generated/` — a Windows `icon.ico` (16,
  24, 32, 48 and 64 px bitmaps and a 256 px PNG, for `rcedit --set-icon`), a macOS
  `icon.icns` (PNG entries `icp4`–`ic10`, 16–1024 px, and Retina `ic11`–`ic14`, for
  `CFBundleIconFile`) and Linux `hicolor/<N>x<N>/apps/<id>.png` (16–512 px) named after
  the identity's id. The native library scales them (new `package_app_icon` NIF) as the
  running app scales the icon, and nothing is written when the master is refused.
- The inspector guide says which system dialogs can hold up an app the inspector drives:
  only file dialogs with no queued answer. GPUI apps never open a system alert, and
  `mix rust.clippy` rejects native code that would call GPUI's `prompt`, whose system
  alert would block an inspector-driven app the way the context menu did (#55).

### Fixed

- The inspector's layout stands at the rendered tree's positions on every screen (#63).
  Components that draw their children themselves (a virtual list's items as they come
  into view, a sidebar's header, groups and items, a status bar's items, an accordion's
  items, a popover's, dialog's, dropdown menu's and tooltip's trigger) numbered the
  elements in them and after them from the wrong place, so colliding positions put ids,
  roles and names on the wrong elements and left the root and items out: `find`,
  `aria_snapshot`, actions, `scroll` and `a11y_audit` went wrong on such screens, while
  `tree` was right. Every element now stands at its node's position with its id, and a
  sidebar's items are in the layout as buttons. Lists that draw only the items in view
  (`UI.virtual_collection`, `UI.virtual_list`, `UI.tree`, `UI.data_table`) read as a
  `list` (`listbox`, `tree`, `grid`) of `listitem`s (`option`, `treeitem`, `row`) named
  by their text, and are scrollable areas: `scroll` over one reports `scrolled` (a data
  table's columns sideways too), and an action or `scroll_to` on an item it doesn't
  draw, named by its text, its role and name or its place among the items (`nth`),
  scrolls it to that item first. A `<text>` with numbers in it (`Message {n}`) names its
  container with them.
- On Wayland compositors without server-side decorations (GNOME, Weston), the window's
  content is the size requested and is no longer cut off at the right and bottom by the
  decorations drawn around it. Screenshots, inspector positions, input and `resize`
  all refer to that content: a screenshot shows no decoration shadow or frame.
- The maintainer aliases backed by `dev/` modules (`mix rust.test`, `rust.fmt`,
  `rust.check`, `rust.clippy`, `rust.headless.clippy`, `rust.core.clippy`) compile
  first, so they work on their own and not only inside `mix ci`.
- `phx-bounds-change` observers keep reporting however many element ids a window has
  shown: they went silent once the runtime had seen 256 ids. An observer that stops
  painting is forgotten a frame later and a closed window's observers with it.
- A deeply nested element tree no longer overflows the native stack and takes down the
  VM. Trees are decoded on their own large stack; one nested deeper than 220 elements is
  rejected with `"native_tree_too_deep"`, and the runtime logs the rejected update
  (shown by `GPUI.Inspector.Log`) and keeps the previous frame.
- Magnified or scaled images no longer pick up a fringe of a neighbouring image's
  colour at their edges.

## 0.2.0 - 2026-09-08

### Breaking changes

- Move programmatic element construction and styling helpers from `GPUI` to
  `GPUI.Builder`; update imports and qualified calls accordingly.
- Return `{:ok, snapshot}` from `GPUI.Session.snapshot/1` and
  `GPUI.Runtime.snapshot/1`. Use `GPUI.Runtime.snapshot!/1` when an unwrapped
  snapshot with raising error handling is desired.
- Return `{:ok, events}` from `GPUI.Runtime.drain_events/1` and
  `{:ok, event, snapshot}` from `GPUI.Runtime.dispatch_event/2`.

### Added

- Add `GPUI.Test.drag/3` for deterministic native mouse dragging between logical
  points, alongside bounds-based targeting and controlled rerender assertions.
- Add structured `GPUI.Runtime.Error` failures for the raising snapshot API.

### Fixed

- Reject malformed text projections, decorations, and style runs consistently
  at the public schema boundary.
- Show readable default combobox placeholders instead of untranslated locale
  keys, while preserving explicitly supplied placeholders.

### Compatibility

- Documented that native Windows windows require an interactive desktop session;
  OpenSSH sessions remain suitable for package and NIF validation.

## 0.2.0-rc.2 - 2026-09-03

### Added

- Added precompiled NIFs for Apple silicon macOS and x86-64 Windows MSVC, with
  both vanilla and `gpui-component` hosts available on every precompiled target.

### Compatibility

- Added no-Cargo precompiled loading for Apple silicon macOS and x86-64 Windows
  alongside the existing x86-64 GNU/Linux support.

## 0.2.0-rc.1 - 2026-09-02

### Breaking changes

- Split GPUI into the coordinated `gpui`, `gpui_components`, and `gpui_native`
  packages. Applications now install conventional controls and the native host
  explicitly instead of receiving both from `gpui`.
- Replaced the monolithic schema with statically composed provider schemas:
  `gpui` owns neutral primitives and specialized vanilla surfaces, while
  `gpui_components` owns conventional control declarations.
- Native consumers now select one complete immutable host, `:vanilla` or
  `:gpui_component`, through `gpui_native`.

### Added

- Added first-class application identity, typed icon metadata, and deterministic
  process-wide identity conflict handling.
- Added bounded runtime information, rendered-tree inspection, formatting, and
  shared tree-query APIs for development and application testing.
- Added focused examples for events, supervised updates, controlled forms,
  multiple windows, BEAM process inspection, image analysis, component stories,
  and supervised pipeline processing.
- Added accessible sidebar, status-bar, separator, switch, slider, radio,
  collection, text, overlay, and native-window behavior across the declarative
  component catalog.

### Changed

- Native rendering is distributed across package-owned `gpui_core`,
  `gpui_components`, and `gpui_nif` crates while retaining one statically
  composed NIF and one GPUI type universe.
- Reworked the example suite around distinct Elixir and OTP use cases, with
  readable text contrast and bounded application-owned state.
- Improved package source builds so unpacked Hex packages resolve both native
  hosts from their coordinated package sources.

### Compatibility

- Added separate x86-64 Linux precompiled NIFs for the vanilla and
  `gpui-component` hosts, targeting NIF ABI 2.15 and GLIBC 2.35 or older.
- Supported targets may load verified precompiled hosts without Cargo or a Rust
  toolchain; other targets retain source-build support.

## 0.1.1

- Corrected native dialog and tabs E2E assertions to prove focus through keyboard activation, moved tab key handling to the composite focus owner, and fixed the programmatic split event spelling.
- Added native tab-list semantics with roving focus, wrapped arrow navigation, Home/End, Enter/Space, accessible Click actions, visible keyboard focus, and disabled interaction exclusion through the controlled change path.
- Added native dialog E2E scenarios for forward and reverse focus containment, Escape policy, controlled closure, and keyboard reopening through the restored trigger.
- Extended release validation with a clean renderer-independent consumer that compiles and runs `GPUI.Test` without building or loading the native NIF.
- Hardened release security validation to fail Rust unsoundness advisories and updated the pinned native dependency graph past the affected `event-listener` release.
- Replaced premature release-compatibility policy with explicit private, unreleased development boundaries while retaining exact current-process protocol validation.
- Added a neutral controlled two-pane native resizable split with bounded sizes, monotonic resize requests, and consumer-owned persistence.
- Added idiomatic optional `handle_window_event/3` callbacks with `{:close, assigns}` approval, plus declarative native window minimum size and resizability.
- Added stable-ID monotonic focus requests and native focus/blur events for buttons, low-level inputs, controlled inputs, and text surfaces.
- Added opt-in, stable-ID, deduplicated native element-bounds events for composing ordinary HTML/Tailwind-like layout with window-fitted layers.
- Added a neutral bounded `<layer>` primitive backed by GPUI anchored positioning and deferred paint priority, documented as a native top-layer escape hatch while ordinary positioning and static presentation remain HTML/Tailwind-like.
- Added GPUI-native relative and absolute positioning with typed inset utilities, including axis, percentage, fractional, arbitrary-pixel, and auto values.
- Added bounded non-editable block projections anchored before or after logical text lines without changing document coordinates.
- Added bounded non-editable inline text projections anchored to explicit UTF-16 positions without completion policy or Rope mutation.
- Hardened controlled dialogs with Escape policy requiring both keyboard and closable flags, native focus trapping, initial content focus, and safe trigger restoration on every close path.
- Added controlled disabled semantics for generic accessible controls, removing pointer, keyboard, Tab, and AccessKit activation while reporting AccessKit disabled state.
- Added generated accessibility interaction classes and native Tab/Enter/Space activation for simple generic controls, including visible keyboard focus.
- Routed generic accessible Click actions through the same normalized native event helper as pointer activation, with no accessibility-specific Elixir event path.
- Generated native accessibility enums, the grouped semantics struct, decoders, and GPUI conversion matches from the authoritative Elixir accessibility specification.
- Added role-constrained neutral accessibility values, selected/expanded/checked states, and orientation with native AccessKit and remote state-transition coverage.
- Centralized generic accessibility vocabulary, identity, and name/description validation in `GPUI.Accessibility` ahead of role-constrained state attributes.
- Added bounded renderer-independent accessibility roles, labels, and descriptions for identified generic elements, including native AccessKit mapping and remote snapshot coverage.
- Documented the pinned GPUI/AccessKit native accessibility boundary, existing component mappings, truthful schema direction, and unsupported claims.
- Made development reload failures observable and recoverable, with pre-compilation syntax validation and atomic multi-window refresh publishing.
- Preserved dynamic multi-window topology, keys, IDs, per-window assigns, and monotonic allocation across source reload; added end-to-end remote client display reconciliation coverage.
- Hardened remote keyed multi-window snapshots with resume coverage, negotiated `:window_topology_v1`, and bounded window metadata and counts.
- Added Phoenix/OTP-style typed view outcomes for opening and closing keyed windows from `handle_event/3` and `handle_info/2`.
- Added local dynamic multi-window topology with stable application keys, monotonic session IDs, and declarative display reconciliation.
- Added neutral bounded text style runs whose foreground color, weight, and style participate directly in native shaping.
- Added explicit solid, dashed, and wavy underline variants to neutral text decorations.
- Added neutral bounded text decorations with range-attached RGB backgrounds and underlines, without diagnostic or language policy.
- Expanded requested range geometry into bounded per-visual-row rectangles for wrapped text.
- Replaced the editable-text demonstration's fixed gutter with consumer-owned line numbers driven by native visible rows, line height, and scroll offset.
- Added declarative scroll-to-position request tokens and asynchronous native point-to-position hit-test events for text surfaces.
- Added bounded declarative range-geometry requests for text surfaces, limited to 64 ranges and emitted only for currently laid-out content.
- Added revision-tagged, deduplicated text-surface viewport and primary-caret geometry events with public coordinate-space types.
- Added native E2E coverage for two editable surfaces sharing one persistent buffer across local typing, external edits, undo, redo, and reconciliation without external-event echo.
- Added the neutral `<text_surface>` renderer primitive, backed by `GPUI.Text.Buffer`, with native immediate input/IME behavior, focus-request tokens, external revision reconciliation, minimal local text transactions, plural selection events, and selection-only revisions that do not pollute document undo history.
- Added generic persistent native Rope text buffers with explicit UTF-16 positions, revisioned atomic transactions, plural selections, idempotent delivery, stale-revision protection, and monotonic undo/redo, without introducing an opinionated editor component.

- Added GPUI-native flex-basis, overflow clipping, whitespace, text alignment and ellipsis/truncation, and cursor utilities to the Tailwind-compatible style protocol.
- Normalized Tailwind-compatible classes on programmatically constructed `GPUI.UI` component trees before serialization, matching template behavior, and fixed `mix gpui.dev --no-compile` native availability detection.

- Expanded the Tailwind-compatible normalizer with flex shorthands, decimal spacing, fractional and percentage dimensions, safe arbitrary pixel/color/opacity values, exact arbitrary radii, and exact preservation of unsupported classes; replaced static minimum-height styles in the showcase applications with `min-h-0` utilities.

- Added bounded renderer-independent window commands with cross-platform modified shortcuts, native post-dispatch matching that preserves focused input behavior, local/remote event routing, deterministic command tests, and command-driven Git, process, and log/trace dogfood workflows.
- Added renderer-independent controlled field composition, visible help/error feedback, input Enter submission, monotonic native focus requests, deterministic submission testing, and validation-driven Settings Form and external-consumer examples.
- Required semantic names for buttons, checkboxes, text inputs, selectors, comboboxes, popover/menu triggers, and dialogs; propagated controlled values, placeholders, password roles, selected labels, and expanded overlay state into native accessibility metadata.
- Added schema-derived ExDoc option tables and precise named option-map types for every public UI and overlay builder, including required events, defaults, enums, accessibility labels, and named slots.
- Added schema-driven public component attribute and event validation, required owner events for editable controlled components, unknown-option rejection, normalized string event keys, clearer stable-ID errors, corrected schema option types, and expanded common-builder documentation.
- Required semantic labels for switches, radio groups, and sliders; propagated switch state, radio orientation, and slider grouping into native accessibility metadata; and enforced one-based tree accessibility positions at both public and native boundaries.
- Restricted lowercase templates to renderer primitives and added compile-time diagnostics for internal component tags, unsupported tags, and duplicate attributes.
- Made runtime mutation, frame, drain, and injection operations return structured custom-display failures without crashing, while retaining authoritative session state for frame retries.
- Added centralized custom-display callback validation with structured startup, synchronization, drain, and event-injection failures.
- Documented local and remote supervision options and now reject invalid polling intervals and remote session TTLs during startup instead of silently disabling lifecycle behavior.
- Made native compilation an explicit consumer opt-in outside tests, so `GPUI.Test`, renderer-independent sessions, and remote servers compile and run without Rust or a native library.
- Added bounded per-connection and per-session remote request admission, explicit overload errors, caller monitoring, and concurrent 50-session load coverage.
- Moved the remote server, acceptor, connection owners, delegated tasks, session coordinators, and application sessions into explicit OTP supervision subtrees with significant-child shutdown semantics and interruptible deferred mounting.
- Split collection validation, native controls/forms, and dialog/tooltip/popover rendering into focused internal modules while preserving source-derived RustQ renderer routing.
- Hardened native image, raster, text-painting, and IME paths against oversized payloads, arithmetic overflow, malformed selection ranges, and recoverable paint failures.
- Hardened remote lifecycle handling with idempotent mount/event retries, resumable bounded event queues, monitored per-session coordinators, concurrent cross-session dispatch without head-of-line blocking, isolated connection owners, structured display synchronization failures, and stale-timer rejection.
- Hardened internal display frame replies, explicit session callback contracts, event-history consistency, idempotent native window reconciliation, and shared collection keyboard navigation.
- Added accessible source-backed data tables with fixed sortable headers, horizontal scrolling, controlled row/cell navigation, numeric alignment, grid metadata, and 100,000-row native coverage; used by BEAM Observatory for process and ETS inspection.
- Added BEAM Observatory with supervised process and ETS sampling, bounded server-local discovery, asynchronous stale-safe object loading, source-owned models, small table slices, filtering, sorting, and selected-object details.
- Moved option, image, text-child, and style decoding from handwritten Rust into typespec-derived contracts, ordinary Elixir macros, and typed Rusty-Elixir.
- Added Elixir Workbench runtime logs with bounded Logger ingestion, asynchronous stale-safe filtering, pause/follow-tail controls, source-backed semantic log rendering, multiline details, retention rollover, and display-side copying.
- Polished the example suite with clearer controlled-state feedback, filtered and empty process states, safe palette action availability, explicit local/remote path semantics, richer settings review, and modernized resource-reference rendering.
- Added an accessible source-backed monospaced code and unified-diff viewer with line numbers, controlled selection/reveal, horizontal scrolling, tab expansion, display-side copying, and 100,000-line native coverage; used by Elixir Workbench for source and diff previews.
- Consolidated component defaults and native attribute types in the shared schema, normalized explicit nil attributes, indexed renderer metadata in one pass, and derived disabled NIF signatures and generated atom references through RustQ metadata.
- Moved primitive element and event-value decoding into typed Rusty-Elixir and centralized source-backed list/tree mechanics in a handwritten uniform-collection core.
- Added accessible source-backed trees with controlled expansion, hierarchical keyboard navigation, structural accessibility metadata, and 100,000-item native coverage; used by Elixir Workbench for repository navigation.
- Added accessible controlled progress, bounded display-side file selection with operation IDs and remote-safe byte payloads, and display-side clipboard buttons.
- Updated Image Palette to use native file selection, reusable progress, user-side CSS clipboard copying, cancellable analysis, and stale-result-safe replacement.
- Added source-backed virtual-list ranges with overscan, unloaded selection/reveal indexes, coalesced native range events, remote forwarding, and deterministic 100,000-row coverage.
- Added Elixir Workbench with bounded repository scans, source-owned tree/diff models, small snapshot slices, status filtering, runtime logs, diagnostics, command actions, and explicit server-local filesystem semantics.
- Added accessible virtualized uniform-height collections with stable row identities, controlled selection, keyboard navigation, and programmatic reveal.
- Added common image decoding into `GPUI.Raster` values and a supervised image-palette application with progress, bounded previews, resource reuse, and CSS export.
- Upgraded generation to RustQ `1.0.0-rc.3` and migrated compiled `defrust` access to the documented `RustQ.Meta.AST` API.
- Derived native atoms, resources, event values and kinds, renderer routing, disabled-feature NIFs, and boundary policy structurally through RustQ and Rust source metadata.
- Moved window and component term decoding into typed Rusty-Elixir `defrust` helpers.
- Added alias-aware component tags, HEEx named slots, and controlled `GPUI.UI.Overlay.popover/1` with keyboard and dismissal focus behavior.
- Added `GPUI.UI.Overlay.tooltip/1` with textual named-slot content, configurable native show delay, and hoverable lifecycle support.
- Added controlled `GPUI.UI.Overlay.dialog/1` with arbitrary GPUI content, optional triggers, focus trapping/restoration, keyboard and overlay dismissal, and local/remote native coverage.
- Added controlled `GPUI.UI.Overlay.dropdown_menu/1` with named items, native popup-menu selection, disabled and checked states, controlled dismissal, and local/remote coverage.
- Added process-global light and dark component theme switching across native displays.
- Added controlled `GPUI.UI.input/1` with stable native entity reconciliation.
- Added native coverage for input editing, rerendering, and theme changes.
- Added packaged `GPUI.Test` ExUnit helpers and `GPUI.Test.Display` for consumer tests.
- Added a typed persistent native component registry with structural duplicate-ID validation.
- Added controlled `GPUI.UI.select/1`, native popup interaction, and semantic test support.
- Generated native component contracts, element variants, decoder/render dispatch, and state-registry accessors from the component schema.
- Added persistent `GPUI.UI.combobox/1` with search events, dynamic filtering, clearing, and local/remote native coverage.
- Added controlled `GPUI.UI.slider/1` with generated numeric contracts, change/release events, persistent reconciliation, and native coverage.
- Added controlled `GPUI.UI.tabs/1` backed directly by `gpui-component` tab bars.
- Added controlled `GPUI.UI.accordion/1` and `accordion_item/1` with arbitrary nested GPUI content.
- Split advanced native component renderers by responsibility and expanded local/remote lifecycle coverage.
- Added controlled `GPUI.UI.switch/1` and `radio_group/1` with disabled radio options and local/remote native coverage.
- Added Switch Enter/Space activation, Radio Group arrow navigation with disabled-option skipping, roving tab stops, and visual Switch loading feedback.
- Added monitored local-runtime and remote-client update subscriptions with typed revisions, normalized events, and synchronized snapshots.
- Added generation-based native frame barriers for local and remote displays without blocking runtime message processing.
- Added completed-frame tokens for deterministic synchronization of native-only hover, focus, tooltip, and input transitions.
- Added deterministic Xvfb visual captures for components and overlays, plus explicit single-purpose screenshot helpers.
- Replaced E2E state polling and sleep-based synchronization with monitored update messages, frame barriers, and mailbox assertions.
- Added structured ExDoc guides and replaced the long-form README with a concise project introduction.
- Preserved upstream component style defaults and constrained full-size Select, Combobox, and Slider controls to their intended layout heights.

## 0.1.0

- Added controlled `GPUI.UI` button and checkbox controls backed by `gpui-component`.
- Added application-wide component assets, initialization, root wrapping, and theme defaults.
- Added local and remote native interaction coverage for component rendering and events.

## 0.1.0-rc

Initial release candidate.

- Renderer-independent `GPUI.Session` and typed `GPUI.Snapshot` boundaries.
- Local native and remote TCP displays with isolated application sessions.
- One process-global GPUI application loop with acknowledged window lifecycle commands.
- HEEx-style templates and a constrained Tailwind-compatible style normalizer.
- Native input, raster resources, resource references, and interactive events.
- RustQ 0.11-generated Rustler exports, Elixir stubs, component metadata, and style dispatch.
- Structured ExUnit E2E coverage under Xvfb/Lavapipe, including pointer, editing, clipboard, controlled-input, and window-close interaction.
- Isolated fast, RustQ freshness, native E2E, and release validation environments.
- Linux CI quality/release gates and an attested, checksummed x86-64 precompiled-NIF release pipeline.
