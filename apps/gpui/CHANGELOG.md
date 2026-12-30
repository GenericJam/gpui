# Changelog

## Unreleased

### Fixed

- `GPUI.Dev.Reload` ignores a file whose name isn't valid UTF-8 in a folder it watches. A
  change to one stopped the watcher. (#146)
- A view callback that takes more than 5 seconds holds up the UI until it returns. It
  stopped the runtime, closing every window and losing their state. `GPUI.Session`'s
  functions wait without a time limit; `snapshot/2` and `dispatch_event/3` take one, and
  remotely hosted sessions still end after 5 seconds. (#148)
- An error in `handle_window_event/3` is logged and leaves the window open with its state,
  as in the other view callbacks. It stopped the runtime. (#148)
- Masked inputs (`UI.input masked={true}`) are never exposed in `GPUI.Inspector` reads
  (`layout`, `find`, `tree`, `aria_snapshot`, `expect`, `events`), action results
  (`fill`, `type`, `compose`, including blanked `effect.stub_calls` arguments), traces
  (`trace.jsonl`, `index.html`, `flow.json`, including `secrets` at any depth), flow
  failure reports, recorded flows (redacting Option/AltGr, dead-key, and Shift combos),
  or `Flow.Codegen` ExUnit output. Masking checks fail closed via
  `Inspector.target_masking/3`. `GPUI.Session` strips the internal `:masked` marker
  before calling `handle_event/3` and sanitizes callback failure stacktraces/reasons for
  masked events while keeping ordinary failures and the real value for the app and
  `GPUI.Runtime.events/1`. Recorded masked inputs write secret placeholder steps
  (`"secret"` instead of `"text"`) that raise naming the field on replay unless
  `secrets: %{"element-id" => value}` is passed (`--secret FIELD` reading
  `GPUI_SECRET_<FIELD>`, or `--secret FIELD=VALUE`, on `mix gpui.inspect run_flow`);
  `Flow.Codegen` emits `System.fetch_env!/1`. `Locator.generated_id?/1` also treats
  synthetic `gpui-elixir-input-` ids as generated. (#127)
- `GPUI.Inspector.Model` and `GPUI.Inspector.dialogs/2` no longer guess open dialogs or
  dialog base offsets from template `open` attributes when layout is available; they
  derive open dialogs in paint order from laid-out `ui_dialog` elements so nested
  dialogs, `dialogs/2`, `modal`, `tab_order`, `covering/3`, and `dialog_close` stay
  accurate. (#127)

### Added

- `GPUI.Application.Icon` gains optional `:small_source`, `default_small_source/0`
  (`"priv/branding/icon-small.png"`), and `small_file/2` (resolving an explicit
  `small_source` or the conventional `priv/branding/icon-small.png` when present with
  default icon config). `mix gpui.icon` gains `--small-source PATH` (square PNG, at
  least 32×32), reports the small icon in check mode when present, and uses it for
  packaging sizes of 32 px and below.
  `mix gpui.doctor`'s icon check reports the small icon when present (no warning when
  absent). Without a small icon, runtime and packaging icons continue to use the
  master image. (#76)

- `GPUI.Stub`, `GPUI.Stub.ReentryError`, and optional `GPUI.Stub.Req` (compiled only when
  `:req` is loaded, backed by `Req.Test`): named dependency fakes with a compile-out call
  seam macro `GPUI.Stub.call/4`, event sinks `GPUI.Stub.sink/2`, an ETS-backed registry
  child `{GPUI.Stub, fakes: [...]}` active only with `GPUI_INSPECT=1`, `GPUI_STUBS`
  boot-time activation, per-stub servers with re-entry detection, and 200-entry call
  logs. Inspector commands `stub` (`with`, `emit`, `reset`), `stubs` (optional `name`,
  `clear`), `effect.stub_calls`, retrying `expect {"stub": {"name", "called", "times"}}`,
  `GPUI.Inspector.stub/2,3` and `stubs/2`, `mix gpui.inspect stub|stubs`, `Flow` replay
  and before/after reset, trace/recorder/`Flow.Codegen.to_exunit` support, and
  `GPUI.Test.stub/3` and `GPUI.Test.stub_calls/2`. (#60)
- `GPUI.Inspector.compose/4` (the endpoint's and MCP's `compose`, `mix gpui.inspect
  compose TARGET [TEXT] [--commit | --cancel | --dead-keys] [--selection S,E]`, a flow
  step) composes text in an input as an input method (IME) does, through the focused
  input's input handler on every platform and headless, without the system's input
  method: marked text (being composed, with an optional selection in it), its commit
  (`commit: true`, with the candidate's text or the marked text as it is), cancelling it
  (`cancel: true`), and dead keys (`dead_keys: true`: `"´e"` marks `´`, then commits
  `é`). The input's `value` includes marked text; the view hears `phx-change` only when
  the composition ends, with the text it left, and none for a cancelled one, as LiveView
  in a browser. The recorder (`record_start`, `mix gpui.record`) takes an input method's
  compositions and dead keys in an input as typing there: the `fill` writes the text the
  input ended up showing (a multi-line run replays them as `compose` steps). (#56)
- `expect` takes `selected` and `expanded` (API, endpoint, MCP, CLI `expect TARGET
  selected`, flows): what `find` and `aria_snapshot` report for list items, tree items,
  tabs and options; an element that doesn't say so reads `false`. `tree` reports
  `expanded` too, as `find` does. (#66)
- `mix gpui.inspect aria_snapshot --json` for the old JSON output (see Changed).
- `run_flow`'s `step_timeout` (`mix gpui.inspect run_flow FLOW --step-timeout MS`,
  `GPUI.Inspector.Flow.run/3`'s `:step_timeout`): a step still running after that long
  is stopped and fails the flow at it, saying how long it had (a traced flow records it
  as that failed step); a step whose own `timeout` is longer gets that plus 5 s. No
  limit without it. (#65)
- `GPUI.Template.bindings/1`: the `phx-*` events a module's templates bind by literal
  name (and those of the components they call), each with its attribute, tag, file and
  line, recorded when `~GPUI` compiles (`file` relative to the directory the module was
  compiled in: in an umbrella, the app's directory). `GPUI.Inspector.Coverage` reports
  use them: each event's `locations` and `rendered`, `never_handled` entries with the
  `file` and `line` they are bound at (a branch that never rendered included), and
  `event (file:line)` in the summary line. A trace's `index.html` starts with its
  coverage. (#86)
- `GPUI.Inspector.Coverage` and the inspector's `coverage` command: the `phx-*` events
  each rendered view bound against those it handled, elements with handlers never acted
  on and view modules never rendered, since a named start, with optional Erlang `:cover`
  line coverage of the app's modules. Traces write it to `coverage.json`; `mix
  gpui.inspect coverage start|stop [NAME] [--cover] [--out FILE]`. (#61) With `cover`,
  the modules stay cover-compiled until the app stops (stopping a collection never
  unloads code a process may run, nor stops a `:cover` already running, such as
  `mix test --cover`'s); collections with `cover` run side by side and restart, each
  counting the lines that ran since its start. A view keeps at most 1000 distinct
  elements and bound events (`capped`). (#96)
- `GPUI.Inspector.minimize/2`, `restore/2`, `maximize/2`, `unmaximize/2`,
  `fullscreen/3` and `move_window/3` (and on the endpoint, `mix gpui.inspect`): the
  window's state changed through the platform window, waiting until the window system
  reports it and the window stopped moving, returning `minimized`, `maximized`,
  `fullscreen`, `display`, `scale`, `screen` and `size`. `move_window` takes screen
  points, or with `display:` a point from that display's corner or none to centre the
  window on it. `windows/1` reports each window's `minimized` (`nil` on Wayland),
  `maximized`, `fullscreen` and `display`; `displays/1` lists the displays (`id`,
  `bounds`, `visible`, `primary`). `display_scale/3` simulates the displays' scale factor
  as the platform reports one (`:system` ends it) and reads it. Views exporting
  `handle_window_event/3` hear `:state` with `%{minimized:, maximized:, fullscreen:,
  display:, scale:}` when it changes (`GPUI.Event` type `:window_state`). (#57)
- `GPUI.Inspector.swipe/4` (a two-finger trackpad swipe: a scroll gesture the content
  follows), `long_press/3` (press, hold `:duration` ms, release; `touch: true` with a
  finger) and `touch/3` (a finger on a touch screen: a tap, or with `by:` a pan), on the
  endpoint and `mix gpui.inspect` too. The recorder writes a left press held still for
  500 ms or more as `long_press` and touches as `touch` steps. (#58)

### Changed

- Breaking change: a coverage report's `never_handled` entries (`coverage.json`,
  `GPUI.Inspector.Coverage`) are maps (`event`, `bindings`, `rendered`, `file`, `line`,
  `locations`) where they were event-name strings. `Coverage.merge/1` still takes reports
  from before (their events count as rendered, with no locations), and a trace's
  `index.html` still shows their never-handled events. (#86)
- Behaviour change: `find` (and `wait_for`) with a selector's `nth` give that one match,
  as actions take it: counted among every item, a virtual list's items out of view
  included, and returned once it is drawn (`[]` before, or when there is no such match).
  Before, `nth` was ignored and every match came back, so reading `.[0]` silently gave
  match 0. (#73)
- Behaviour change: the inspector's JSON (`assigns`, `expect`'s `observed`, traces, the
  MCP tools, the CLI) writes a `DateTime`, `Date`, `Time` or `NaiveDateTime` as ISO 8601
  text instead of its struct fields; `expect assigns` compares one with its ISO 8601
  text. (#73)
- Behaviour change: `mix gpui.inspect aria_snapshot` prints the outline as text
  instead of one escaped JSON string; `--json` (or the endpoint) gives `{"snapshot":
  ...}` as before. (#73)

### Fixed

- OS accessibility comparison resolves select option labels and retains off-screen live
  regions (#120). Wrong labels/text and missing regions still report differences;
  ordinary visual snapshots keep their application values and visibility rules.

- OS accessibility comparison APIs and platform readers appear in the package's API
  reference, and package documentation builds without hidden-module link warnings. (#116)
- `GPUI.Stub` no longer fails supervisor startup when `GPUI_STUBS` names an unregistered
  fake or when no fake modules are registered (for example in a `:prod` release started
  with `GPUI_INSPECT=1` and `GPUI_STUBS` set). Unknown or unregistered names in
  `GPUI_STUBS` log one warning naming them and are ignored (and with no fakes registered,
  malformed `GPUI_STUBS` values are warned about and ignored too); explicit runtime
  `GPUI.Stub.enable/2` and inspector `stub` requests remain strict. (#110)
- `GPUI.Inspector.Flow.Codegen.to_exunit/2` (`mix gpui.gen.flow_test`) writes a flow's
  `swipe`, `long_press`, `touch`, `minimize`, `restore`, `maximize`, `unmaximize`,
  `fullscreen` and `move_window` steps as their `GPUI.Inspector` calls with their
  options; before, each became a comment saying it only looks at the app, and the
  generated test silently skipped it. A step that changes or checks the app but has no
  call there now fails the export naming the step and its command; steps that only look
  stay comments. (#100)
- `a11y_audit` no longer reports contrast for text behind an open modal dialog: it
  measured the colours the dialog's overlay dims it to (CaraScan's search field behind
  the Rename dialog). With a modal open, contrast is measured in the dialog only, the
  result's `contrast.behind_modal` counts the text left out and `modal` names the
  dialog. (#70)
- `text_scale` on an app whose `ui_scale` isn't `:system` says it changes nothing
  there: the result carries a `note` pointing to `ui_scale`. (#71)
- Inspector papercuts (#73): `wait_for` with a string that matched only as part of
  longer text, and an `expect text` that passed that way, carry a `note` saying so and
  how to match the whole text (`exact`); the endpoint replies, the CLI and the MCP tools
  write floats out (`2000.0`, not `2.0e3`); the reply shapes of `find` (an array),
  `wait_for` (`{query, found}`) and `assigns` (the map itself) are documented in their
  specs and the guide.
- The inspector's `eval` honours `timeout` (`mix gpui.inspect eval CODE --timeout MS`):
  code still running then is stopped and the command fails with `eval didn't return
  within MS ms; it was stopped`. Before, the option was ignored and a stuck `eval`
  never answered. With a timeout the code runs in a process of its own, killed even if
  it traps exits; without one it runs as before, in the connection's process, as long
  as it takes. What the code raises is still the error. (#65)
- `mix gpui.inspect` in an application project can skip compiling dependencies first:
  the `gpui.inspect` alias in the inspector guide ("From a terminal"), added to the
  app's `mix.exs`, runs the GPUI the app was last built with (and builds it only in a
  project where it never was), so a changed GPUI path dependency no longer rebuilds its
  NIF before the command, or crashes the build with `:epipe` when stdout is piped to
  `head`. (#64)

## 0.2.0-carascan.1 - 2026-12-19

### Fixed

- An idle runtime no longer renders every window on each display poll (about 60 times
  a second) only to drop the result; views render when events, messages or refreshes
  change them.
- View updates thrown away because a render, an event handler or `handle_info` raised
  (or returned something invalid) are logged as errors, so they show in the inspector's
  `logs`, its health error count and a smoke-flow step's errors instead of looking like
  lost input.
- Tailwind class normalization no longer crashes with `ArgumentError` when the process
  that first normalized a class exits: the cache table has a process of its own that
  lives as long as the VM.
- Static class styles whose values are maps or tuples of more than two elements compile
  into `~GPUI` templates.
- An app fetched as a dependency no longer takes its parent's `_build`, `deps` and
  config as an umbrella's when that directory happens to contain a `mix.exs`.
- Inspector reads (`find`, `layout`, `tree`, `aria_snapshot`, `at`, `expect`, and the
  checks actions wait on) right after `GPUI.Runtime.send_view/3`, or anything else the
  runtime synchronized, see what the view rendered: they wait for the window to draw
  the display's latest tree. Before, a read could get the frame before it, so an
  element the message had just added was missing about one time in four (#33).
  `send_view/3`'s documentation says what it waits for and what it doesn't. A window
  that doesn't draw (minimized, or hidden) fails such a read with a message saying so
  once the action's, `expect`'s or `wait_for`'s `timeout` passes (5000 ms for other
  reads), instead of returning the frame before; one other windows cover draws while a
  read waits for it (#54).
- The inspector and the recorder pair a window's layout with the tree that frame drew.
  Before, a read could take a frame's layout with the tree the view rendered after it
  (pictures or icons arriving just after start), and every element after the change got
  its neighbour's id and role: an icon read as a second copy of the text field beside it
  (CaraScan's 1 in 4 e2e failure). A display can name the tree each frame drew (the
  layout's `generation` and `tree`, `c:GPUI.Display.inspect_layout/2`; the native
  display does): the read is then that frame with that tree, also while the view keeps
  changing. With other displays a read during which the window's tree changed is made
  again, and one that never sees it hold still before its timeout fails saying so;
  announcements and other windows' changes don't count. The recorder reports what a
  field shows only from a window it just read as drawn: before, a window it couldn't
  read reported its last model's text, which could drop what was typed from the `fill`.
- Lines painted with `UI.paint` inside a `rounded-* overflow-hidden` element are clipped
  to its rounded corners, as pictures and backgrounds are; before, an outline along the
  element's edges kept square corners past the rounded ones.
- An `img` showing a `GPUI.ResourceRef` with no installed resource and no streamed
  frame (a stream not opened yet, or closed) draws nothing, as `GPUI.Stream`'s docs
  say, instead of a dark red "missing resource" box.
- `a11y_audit` no longer reports the unchecked radios of a radio group (radios in an
  `accessibility_role="group"`) as `keyboard` findings: they count as reached by the
  arrow keys from the group's one Tab stop. Radios in no group, or in a group Tab never
  reaches, are still reported. (#34)
- A `nil` or repeated `:key` in a template still raises under Mix's dev and test
  environments. Elsewhere (a release, `MIX_ENV=prod`) it no longer crashes the view:
  one warning is logged per template site, repeats render under derived ids (`key~2`,
  ...) and nil keys under the first free `nil~1`, `nil~2`, ..., so components and
  focusable elements, which need an id, render too. Set it with
  `config :gpui, :strict_keys`. (#37)
- The recorder (`record_start`/`record_stop`, `mix gpui.record`) writes a `fill` with
  the text the field held when Enter, Tab or a click ended the typing, also when that
  key comes right after the last keystroke or the field goes away with it; before, it
  could write the shorter text the view had rendered so far. Displays report that text
  as observed inputs' `value` (`c:GPUI.Display.observe_input/2`), and the inspector
  reads a `UI.input`'s value as it shows now rather than as the view last rendered it.
- The recorder writes keys as the keyboard sent them, so a flow replays a hold as the
  person did it: a `repeat: false` shortcut runs as often as it did, not once per
  repeat, and a repeating one gets its repeats. A key pressed and released with nothing
  in between is one `press` (with the `repeat` count of the auto-repeats right after
  it); when a click, typing or other input comes while it is down, its `press` has
  `release: false`, each run of its repeats (also with modifiers pressed or released,
  in another window, or longer than one press replays) is a `held: true` press, and its
  release a `held: true` press of its own or the end of the last run. A key held into
  or out of an input is text in the `fill` there; repeats elsewhere stay repeats.
  Choosing in a select drops the repeats that moved its highlight and keeps the
  release of a key held through it, after the `select_option`. A key that repeats or
  comes up under another name (a shifted symbol is named by what it types, without the
  Shift, so Ctrl+Shift+= goes down as `ctrl-+` and, Shift released first, comes up as
  `ctrl-=`) is the newest one-character key down in its window, so its release is
  still written, under the name it came up as. Displays mark a held key's repeats
  `held` and report key releases (`"key_up"`) in observed input
  (`c:GPUI.Display.observe_input/2`). (#38)
- `expect assigns` (flows, MCP, CLI): a `MapSet` equals a JSON list of its elements in
  any order (`[]` for an empty one) and a tuple a list; tuples inside sets, lists and map
  keys no longer crash. `assigns`, `expect`'s `observed` and traces write sets as lists.
  A target with its shell quotes left on (`'#save'`, as Windows' `cmd.exe` passes it)
  means that id. (#37)

### Added

- Held keys: `shortcut(id, key, repeat: true | false)` / `GPUI.Command`'s `repeat:`
  says whether a key held down runs a window command again. By default `space`,
  `enter` and `escape` commands run once per press (activation keys) and others repeat
  (a behaviour change for the first three, see Changed);
  a repeated command's event carries `value: %{repeat: true}`. `GPUI.Test.press(ui,
  key, repeat: n)` sends `n` auto-repeated key downs before the release, and the
  inspector's `press KEY --hold MS` / `--repeat N` (`hold`/`repeat` in flows and MCP)
  holds a key with the OS's auto-repeat timing through the same input path;
  `release: false` (`--no-release`) leaves it down and a later press of it with
  `held: true` (`--held`) goes on holding it, with other steps between (`held: true`
  alone releases it). Displays get `"key_down"`, `"key_repeat"` and `"key_up"` from
  `c:GPUI.Display.inject_input/3`. (#38)
- The inspector's `health` reports the native library the app loaded (`native`: build
  variant, cargo features, profile, the source checkout and its commit, the file's path
  and build time), and `windows` what the operating system knows each window by: its
  native `handle`, the process's `pid`, `dpi`, `icon` (whether it shows the application
  icon, and the sizes) and `app_id` (Windows AppUserModelID, Linux `WM_CLASS` / Wayland
  `app_id`, macOS bundle id).
- `mix gpui.inspect` (`GPUI.Inspector.Client.endpoint/1`) says when the `--pid`, or the
  app that wrote the `--file`, has exited, naming the running copies of the app
  (`endpoint … belongs to pid …, which is running`) instead of driving one of them, and
  notes on stderr when it drives an older endpoint than one an app that exited left: an
  app that allows one instance hands off to its running copy and exits.
- State styles: containers paint differently while hovered, pressed or focused, with
  the Tailwind variants `hover:`, `active:`, `focus:`, `focus-visible:`,
  `focus-within:`, `group-hover:` and `group-active:` (groups marked `group`, or
  `group/<name>` with `group-hover/<name>:`). A variant takes paint only: background,
  text and border colours, opacity, and `visible` / `invisible` (new, also as plain
  classes: hidden but keeping its place); layout classes in a variant are unsupported
  classes. The `style` keyword takes the same as the `states` and `group` styles
  (`GPUI.StateStyle`). See "State styles" in the layout guide.
- Inspector elements list their state styles (`states`) and the states that hold now
  (`interaction`: `hover`, `active`, `focus`, `focus-visible`, `focus-within`,
  `group-hover[/name]`, `group-active[/name]`); an element a state hides is not
  `visible`. `GPUI.Inspector.expect/4` takes `interaction:`, as do the inspector
  endpoint, `mix gpui.inspect` and `mix gpui.server`'s tools.
- `<scroll>` shows a scrollbar while its content overflows (`scrollbar={false}` leaves
  it out), reports where it is with `phx-scroll` (`offset_y`, `max_offset_y`,
  `viewport_height`, `content_height`; at most every 50 ms while scrolling, the last
  offset always delivered), and is scrolled by the view: each new `scroll_request`
  scrolls to `scroll_to` (`"top"`, `"bottom"` or the id of an element inside) or to
  `scroll_top`. Its offset lives as long as it is rendered, in its own window. See
  "Scrolling" in the layout guide.
- In inspector layouts a `<scroll>` has `scroll`: its `offset`, `max` and scrollbar
  `thumb`. `GPUI.Inspector.scroll/4` checks the offset the wheel left the area under the
  pointer at (`scrolled`, and an error when it could scroll but didn't follow), and
  `scroll_to/3` returns the area's offset; the same on the inspector endpoint and in
  `mix gpui.server`'s tools.
- `GPUI.Inspector.pinch/4` (`pinch` on the inspector endpoint and `mix gpui.inspect`):
  a trackpad pinch on a target, magnifying by a factor around the pointer, `cancel: true`
  for a cancelled one. `scroll` takes `modifiers` (`["primary"]` is Ctrl/Cmd + wheel,
  which zooms a `UI.pan_zoom`). A pan/zoom viewport is in layouts with the feature
  `pan_zoom`, its zoom as its `value` and its view as `pan_zoom` (`pan_x`, `pan_y`,
  `scale`, `zoom`). The recorder writes a person's trackpad pinch as a `pinch` step and
  keeps the modifiers held on wheel turns (Ctrl/Cmd + wheel replays as a zoom, not a
  pan); a wheel turn over a pan/zoom viewport targets the viewport.
- `GPUI.Runtime.announce(runtime, window, text, politeness \\ :polite)`: one-off screen
  reader announcements without a hidden live region in the template (the
  `c:GPUI.Display.announce/4` callback); subscribers get them in
  `GPUI.Runtime.Update`'s `announcements` and the inspector's `announcements` records them.
- `img` takes `alt`: its text alternative, or with `alt=""` a decorative image, left out
  of the accessibility tree and of `a11y_audit`'s `alt` rule. The `alt` rule also skips
  images inside a named button or other control.
- The inspector's `find` and `aria_snapshot --format tree` give an element's
  `description` (`accessibility_description`, or its `title` when something else names it).
- Streamed image resources for live video and camera frames (guide: "Live video and
  camera frames"): `GPUI.Runtime.stream_resource/3` opens a `GPUI.Stream` that every
  `<img raster={GPUI.ResourceRef.new(id, :raster)}>` shows; `GPUI.Stream.push/3` hands
  a JPEG, RGBA, BGRA, NV12 or YUY2 frame to the display without a resource
  replacement, a view render or a snapshot per frame. The display decodes off the BEAM
  schedulers and never queues: when frames come faster than the windows draw, the
  latest wins and the rest are dropped (`GPUI.Stream.stats/1`); frames show in push
  order. `GPUI.Stream.await_presented/3` waits until a window drew a frame. A stream
  lives until `GPUI.Stream.close/1`, its owner's exit or the runtime's stop. Displays
  provide it through the optional `c:GPUI.Display.open_stream/3`.
- `title` on `div`, `button`, `span`, `scroll`, `list` and `item`: a tooltip drawn in
  the window under the element after the pointer rests on it, or it has keyboard focus
  (focusable elements with an `id`), for 500 ms of animation time (`advance/2`, the
  inspector's `clock`); leaving, a press or Escape hides it. It uses the app's theme
  colours (the window's light or dark appearance without gpui-component) and the UI
  scale. The title names an element that has no other name and describes one that has.
  `GPUI.Test.hover/2` rests the pointer on an element in native tests.
- The inspector reports a text run drawn cut short (`truncate`) with `truncated: true`
  in `find`, and `- text [truncated]: <whole text>` in `aria_snapshot`; its `text` and
  name are always the whole string.
- `GPUI.Test.accessible/2` and `aria_snapshot(format: :tree)` mark a multi-line text
  field `multiline: true`.
- Recording a person's session as a flow (guide: "Recording a person's session"):
  `GPUI.Inspector.record_start/2` and `record_stop/1` (endpoint `record_start` /
  `record_stop`, `mix gpui.inspect record_start [FLOW.json]`) turn real mouse and
  keyboard input into steps with stable targets (`#id`, else role and name, else text):
  `click` / `dblclick` / right clicks, `drag`, one `fill` per input with the text it
  ended up showing, `type`, `press` (with `primary` for the platform's command key),
  coalesced `scroll`, `select_option`, `drop_files`, and `file_chooser` answers queued
  before the action that opened a system dialog. The flow file is rewritten as the
  recording grows; inspector input is never recorded. Displays observe real input
  through the optional `c:GPUI.Display.observe_input/2` (`GPUI.Runtime.observe_input/2`);
  `native_ui(:take_answered)` reports how a person answered system file dialogs;
  `capabilities` reports `record`.
- Performance in the inspector (guide: "Performance"): `GPUI.Inspector.perf/2`
  (endpoint `perf`, `mix gpui.inspect perf [SINCE] [--mark NAME]`) reports, since a
  named mark, each window's frames with their build-and-paint time (average, 95th
  percentile, slowest, slow frames over `slow_ms`) and the BEAM's and the process's
  resident memory with their growth; marks are taken after a garbage collection.
  `expect perf:` checks `max_frame_ms`, `p95_frame_ms`, `avg_frame_ms`, `slow_frames`,
  `min_frames`, `memory_growth_mb` and `beam_growth_mb` against a mark; flows replay
  marks. Every trace step records the frames drawn and memory during it, shown in the
  viewer. Displays time frames through the optional `c:GPUI.Display.frame_times/3`
  (`GPUI.Runtime.frame_times/3`); `capabilities` reports `frame_times`.
- Trace video: `trace_start` with `video: true` (`--video`, `fps`, `video_max_s`) records
  the window continuously (development builds, headless too) into `video.png`, an
  animated PNG played beside the steps in `index.html`, each step marked with its time
  in it. Frames are written to disk as they are captured, unchanged ones not repeated,
  within a duration and size limit. `GPUI.Inspector.PNG.write_animation/2` and
  `decode_animation/1` write and read animated PNGs. Trace headers note the recording
  `os_pid`.
- Keyboard focus lets go when the user is done with a control: Esc that nothing in the
  window handles, and a click where nothing takes the focus, release it, so the window's
  plain-key shortcuts (Space, Enter) work again after Tab landed on a button. On by
  default; `release_focus(false)` in a `window` block (`GPUI.WindowSpec` `release_focus`)
  turns it off. `GPUI.Runtime.blur/2` releases it from the app (also from a view's
  callbacks).
- `shortcut(id, keys, priority: :window)` (`GPUI.Command.new/3`): the shortcut wins over a
  focused button, link or radio, which then doesn't activate; a focused text field still
  types the key. Window snapshots' commands are `{id, shortcut, window_priority?}` and
  carry `release_focus`.
- `GPUI.Test.aria_snapshot/2` and `GPUI.Test.accessible/2` for native UIs: the window's
  accessibility tree as the platform's screen reader adapters get it (role, name, value,
  states, focus, live politeness), as an outline or nodes, and one node by id,
  `:focused` or role and name. Native UIs take `commands:` and `release_focus:` options
  (`use GPUI.Test, native: [...]`).
- The app's environment from the inspector (guide: "UI scale, text size, appearance and
  clipboard"): `GPUI.Inspector.ui_scale/2` (endpoint `ui_scale`, `mix gpui.inspect
  ui_scale [SCALE | system]`) reads or sets the app's UI scale or makes it follow the
  system's text size; `text_scale/2` (`text_scale`) simulates the user changing the
  system's text size, which an app with `ui_scale: :system` reacts to exactly as to the
  real change; `appearance/2` (`appearance light | dark | system`) makes every window
  report that appearance, so views hear `:appearance` as for a system switch;
  `clipboard/2` (`clipboard [get | set TEXT | clear]`) reads, sets or clears the app's
  clipboard. None of them changes the operating system's settings. Flows replay the
  changes; traces capture screenshots around scale and appearance changes. Displays
  provide them through the optional `c:GPUI.Display.environment/2`
  (`GPUI.Runtime.environment/2`); `capabilities` reports `environment`.
- A window's root view hears `handle_info({:ui_scale, scale}, assigns)` when its
  display's UI scale changes (the `:ui_scale` event).
- `~GPUI` templates take HEEx's `:if={expr}` and `:for={item <- items}` on elements,
  components and slot entries (an `:if` beside a `:for` filters its items), with
  `:key={expr}` giving each repeated element its `id`. They build the same elements as
  a hand-written `if`/`for` spliced in with `{...}`. Misused directives (`:for` without
  one generator, `:key` without `:for` or beside `id`) and any other `:`-attribute are
  compile errors naming the problem.
- `GPUI.Inspector.click/3` on a select or combobox takes `option:` (endpoint and flows
  `"option"`, `mix gpui.inspect click TARGET --option OPTION`): it opens the list and
  chooses the option by label or value in one step, reporting the change as
  `select_option` does. A click without it says in its verdict that it only opened the
  list and how to choose.
- Accessibility checks an agent can assert on (guide: "Accessibility checks"):
  `GPUI.Inspector.a11y_audit/2` (endpoint `a11y_audit`, `mix gpui.inspect a11y_audit`)
  returns findings with their rule, severity, element, message and fix: controls
  without an accessible name, inputs without a label, images without a text
  alternative, click handlers without a role, roles without their state, duplicate ids,
  controls Tab doesn't reach, focus traps, hidden Tab stops, and text below WCAG AA
  contrast, measured from the resolved styles (or, where they can't tell, a capture);
  `GPUI.Inspector.tab_order/2` (`tab_order`) walks Tab and Shift+Tab through the window's
  own key bindings and reports the order, traps, hidden and unidentified stops, then
  puts the focus back; `GPUI.Inspector.announcements/2` (`announcements`) lists what
  live regions (`accessibility_live`, the `status` role) announced, recorded
  continuously while inspection is on (`GPUI.Inspector.Announcements`). `expect` takes
  `tab_order: [...]`, `a11y: %{max: 0, ...}` and `announced: text`; flows replay
  `announcements` with `clear`. `GPUI.Inspector.A11y` holds the rules and the contrast
  math.
- `GPUI.Inspector.drop_files/4` (the endpoint's `drop_files`, `mix gpui.inspect
  drop_files TARGET PATH...`) drops files onto a target as dragging them in from
  Finder, Explorer or a file manager does: the window gets the operating system's
  file-drag sequence (enter with the paths at the nearest window edge, moves to the
  target, drop; `cancel: true` leaves without dropping), so `UI.drop_target` sends
  `phx-drag-enter`, `phx-drag-move` and `phx-drop` (or `phx-drag-leave`) and draws its
  drag-over state. Paths must exist. The result's `outcome` names the drop target that
  took the files, or why none did; flows replay it. Displays receive it as the
  `"file_enter"`, `"file_move"`, `"file_drop"` and `"file_exit"` kinds of
  `c:GPUI.Display.inject_input/3`, and layouts mark drop targets for files with the
  `file_drop` feature.
- Animation clock control, like Playwright's clock: `GPUI.Inspector.clock/3` (the
  endpoint's `clock`, `mix gpui.inspect clock [pause|resume|finish|advance MS]`)
  pauses animation time, advances it by exact milliseconds, finishes animations
  (finite ones at their end, repeating ones at their start) or resumes it, and
  returns once the windows have drawn the new frame; the text caret is hidden
  (`caret: :initial` draws it steadily) while time stands still. Displays provide
  it through the optional `c:GPUI.Display.clock/2` (`GPUI.Runtime.clock/2`);
  `capabilities` reports `clock`.
- Window commands accept plain-key shortcuts (`r`, `delete`, `shift-down`) and
  named keys (arrows, Home/End, Page Up/Down, Delete, Backspace). Plain-key
  commands yield to focused text inputs and to controls that handle the key.
- Pointer clicks report held modifiers as `value: %{modifiers: [...]}`
  (`:primary`, `:ctrl`, `:alt`, `:shift`); `GPUI.Test.click/3` accepts
  `modifiers:`.
- `GPUI.Inspector` inspects and drives a running app: every element's, text run's,
  image's and `GPUI.UI` control's laid-out bounds, paint order and interactions
  (`layout/2`, `tree/2`, `find/3` by id, label or text), what a press, drag or drop
  at a point reaches (`at/3`), open dialogs (`dialogs/2`), PNG screenshots of a window
  or of one element (`screenshot/3` with `target:`, written to a path or returned as
  bytes) that the app renders itself in development builds, with no external capture
  tool, the same on macOS, Windows and Linux and whether or not the window is covered (also
  `GPUI.Runtime.capture_window/3`), and real pointer, key and typing input
  dispatched into the window regardless of focus (`click/3`, `drag/4` with a
  dropped-or-why-not `outcome`, `move/3`, `down/3`, `up/3`, `scroll/4`,
  `scroll_to/3`, `press/3`, `type/3`), each
  reporting its `effect` (events handled, assigns changed, redrawn, a verdict).
  `settle/2` and `wait_for/3` wait on the app. `GPUI.Inspector.Log` keeps recent log
  messages behind marks; `GPUI.Inspector.Diagnostics` reports health, stale modules
  (`attest/0`), recompiles into the running app (`reload/1`) and evaluates code. With
  `GPUI_INSPECT=1` each runtime opens a local endpoint for `mix gpui.inspect` and
  other tools (`GPUI.Inspector.Server`). Displays provide it through the optional
  `c:GPUI.Display.inspect_layout/2`, `inject_input/3`, `inspect_window/2` and
  `capture_window/3` callbacks; the native display records layout only once
  something asks. `GPUI_INSPECT_FILE` names the endpoint file, for harnesses that
  start the app.
- `GPUI.Inspector` drives an app the way Playwright drives a page, for agents:
  - every element carries its state: `visible` (not zero-sized, outside the window
    or clipped away by a scrolling container), `enabled`, `checked`, `selected`,
    `value`, `focused`, `editable`, its `role` and accessible `name`;
    `aria_snapshot/2` outlines the window as an accessibility tree, with each
    element's `#id` (a ready target) after its name;
  - targets can be selectors (`GPUI.Inspector.Locator`): `role` with `name`, `text`
    (substring, `exact: true`, or `/regex/`), `label`, `test_id`, `tag`,
    `has_text`, `within`, `nth`, and `position` (where in the element the action
    lands); a target that matches nothing names the closest candidates, one that
    matches several lists them;
  - actions wait until their target exists, is visible (scrolling it into view),
    unmoved across two drawn frames (so a dialog still animating in is waited
    for), enabled and would receive the input, and say which check failed and
    what covers it when it never does (`force: true` skips the checks); an open
    dialog's content is part of the layout, and the page behind it takes no input;
  - new actions: `dblclick/3`, `hover/3`, `fill/4` and `clear/3` (verified, so an
    app that rewrites a controlled input is reported), `check/3` and `uncheck/3`,
    `select_option/4`, `focus/3`, `blur/2`, `press/3` (replacing `key/3`, with a
    `target:` and `modifiers:`), and window `resize/3`, `activate/2`, `close/2`;
  - `expect/4` asserts text, value, visibility, enabled, checked, focus, a match
    count or an assigns path, retrying until it holds and reporting what it last
    saw (a target matching several elements is reported as such, not as absent);
  - with `GPUI_INSPECT=1`, `file_chooser/3` queues the answer to the next file
    dialog, which then opens no system dialog (with nothing queued the system
    dialog opens as usual); `menus/2` lists the application menus and `menu/3`
    chooses an item;
  - `GPUI.Inspector.Server.specs/0` (the `specs` command) describes every endpoint
    command with a JSON-Schema of its arguments, and `GPUI.Inspector.Client` finds
    running apps and talks to them; `mix gpui.inspect` gains every new command.
- Traces and replayable flows for the inspector, as Playwright records traces:
  - `trace_start` / `trace_stop` (endpoint and `mix gpui.inspect`; from Elixir
    `GPUI.Inspector.Trace`) record every command in between as a step in
    `trace.jsonl`, written as each step finishes: arguments, result or error,
    duration, verdict, logged warnings and errors, and for actions and assertions
    screenshots before and after (development builds) and the accessibility
    outline after. Stopping writes `index.html`, a self-contained viewer, and
    `flow.json`, the steps that changed or checked the app and succeeded;
  - flows (`GPUI.Inspector.Flow`, the `run_flow` command) replay those steps,
    stop at the first that fails and report it, and fail when the runtime's
    processes died or restarted or errors were logged during the flow;
  - a request with `"trace": false` stays out of a recording trace;
    `GPUI.Inspector.Client.request/5` takes `trace: false`.
- `file_chooser(runtime, :clear)` (`clear: true` on the endpoint, `--clear` in
  `mix gpui.inspect`) drops queued file-dialog answers no dialog used.
- `GPUI.Inspector.opened/2` (the `opened` command, `mix gpui.inspect opened`) lists
  the URLs and paths the app handed to the system to open or reveal while inspected,
  oldest first (the last 100); `clear: true` (`--clear`) also forgets them. A
  headless app opens none of them, so this is where an agent sees them.
  `c:GPUI.Display.native_ui/2` takes `:take_opened`, and `:describe` includes
  `opened`.
- The inspector's `reload` also recompiles the application's path dependencies (a
  GPUI checkout), and when a NIF's Rust sources or library changed it compiles
  nothing and answers `restart_required: true` with the changed files instead of
  loading a native module into the running VM.
- `div` containers can be application drag sources (`drag_id`, `drag_label`,
  `drag_image`, `phx-item-drag-start`, `phx-item-drag-end`) and drop targets
  (`phx-item-drag-over`, `phx-item-drop`, `drop_axis`) for reordering within a
  window; `GPUI.Test.item_drag/5` dispatches the same facts. The preview sits
  just below and right of the pointer: `drag_image` (a raster resource id, e.g.
  a thumbnail) above the label.
- Views exporting `handle_window_event/3` receive `:appearance` with
  `%{value: :light | :dark}` when the window opens and whenever the OS
  appearance changes.
- Installed raster resources are converted to GPU images once; frames that
  reference them reuse the same image instead of copying and re-uploading the
  pixels. Sized `<img>` elements scale their raster to fit inside their box,
  keeping its shape, centred.
- `GPUI.Display.Native` accepts `fonts:` (font files to register) and
  `font_family:` (default family for every window).
- Live regions: `accessibility_live` (`"polite"`/`"assertive"`) and the `status`
  role; screen readers announce a live region when its name (its text, when it has
  no label) changes.
- Tab and Shift+Tab with nothing focused (a new window, or after a click let go of
  a button) move to the first or last tab stop; click controls with an `id`
  register their focus handle, so focus events and the inspector reach them.
- Screenshot assertions, like Playwright's `toHaveScreenshot`:
  `GPUI.Inspector.expect(runtime, target, screenshot: "name")` (the endpoint's
  `expect {"screenshot": ...}`, `mix gpui.inspect expect screenshot NAME`) waits
  until the window (or element) stops changing, finishes animations and hides
  the caret, and compares it with a per-platform baseline
  (`test/screenshots/<name>-<darwin|linux|windows>.png`, or `GPUI_SCREENSHOTS_DIR`),
  retrying until it matches. `threshold`, `max_diff_pixels`,
  `max_diff_pixel_ratio` and `mask` set what counts. A missing baseline is
  written and the assertion fails; `update: true`, `GPUI_UPDATE_SCREENSHOTS=1` or
  `run_flow`'s `update_screenshots` rewrite baselines. A mismatch writes the
  expected, actual and diff images into the trace step (shown side by side in its
  viewer) or `_build/gpui_screenshots/`. `GPUI.Inspector.Screenshot.compare/3`
  compares two PNGs; `GPUI.Inspector.PNG` reads and writes PNGs in plain Elixir.
- Templates: `:else` (after an `:if` sibling; `:else :if={...}` continues the chain) and
  `<template>`, which repeats or shows a group of siblings (`<template :for={...}>`,
  `:if`, `:else`) without adding a wrapper element.
- Tailwind `gap-x-*` and `gap-y-*` (spacing scale or arbitrary pixels, `gap-x-[10px]`)
  set the column or the row gap alone.

### Changed

- Behaviour change: a window shortcut on `space`, `enter` or `escape` no longer repeats
  while the key is held down: it runs once per press (the new per-key `repeat:`
  default, see Added). An app whose shortcut on one of these keys relied on repeating
  while held now gets one command per press; opt back in with `repeat: true`
  (`shortcut("next", "space", repeat: true)`, or `GPUI.Command`'s `repeat:`). Other
  keys repeat as before, their repeats now marked `value: %{repeat: true}`. (#38)
- Behaviour change: the inspector's JSON (`assigns`, `expect`'s `observed`, traces, the
  MCP tools) writes a `MapSet` as a list of its elements, `[]` when empty. Before, the
  set's internal struct leaked out as `{"map": {...}}`, so a check that compared an
  assign with `%{"map" => %{}}` must now compare it with `[]` (or match both while
  supporting older GPUI). (#37)
- Screenshot baselines are per display scale as well as per platform:
  `<name>-<platform>.png` at scale 1 and `<name>-<platform>@2x.png` (`@1.5x`, ...) at
  others, so a capture on a 2× display is compared with a 2× baseline (and a missing one
  is written) instead of failing against a 1× one with "2560×1600 vs 1280×800". Baselines
  made at scale 1 keep their names. `GPUI.Inspector.Screenshot.baseline_path/3` takes the
  scale.
- Inspector `windows` gives each window's `size` as its content is now, in window points
  (it gave the template's opening size, in template points), when the display reports it
  (`content_width` / `content_height` from `c:GPUI.Display.inspect_window/2`).
- Inspector `capabilities` reports `screenshot: false` when the display says captures
  can't work here (the new optional `c:GPUI.Display.capture_support/1`), and a screenshot
  the display can't take there fails with its reason.
- Inspector `find` with text lists the element whose id is exactly that text first, then
  those whose label, name or text it is, then the rest (it was paint order only, so
  `find search` could put `#search-clear` before `#search`).
- Inspector `perf` with `mark:` reports the memory the mark stores, after its garbage
  collection (it reported memory before the collection, so the growth since the mark
  didn't add up); `memory.after_gc: true` says when memory was read after one.
- Inspector `aria_snapshot` in `format: "tree"` gives a select's or combobox's
  `options` (label and value), which aren't in the tree while its list is closed.
- `GPUI.Stream`'s documentation says how a stream follows its owner across restarts
  and how to measure a stream's frame rate from `stats/1`.
- A keyed `:for` raises `ArgumentError` naming the template's file and line when a
  `:key` is `nil` or repeats another item's (it used to give the id `""` or two
  elements with the same id), and its `id` takes the `:key` attribute's place, so the
  element equals one written with `id=` there.
- A filter in `:for={a <- items, a > 1}` gets a compile error that suggests `:if`
  beside `:for`.
- A `<button>`'s default padding (10 × 6 px), 6 px rounding and pointing-hand cursor
  now give way to the template's own classes (`px-1`, `py-0`, `rounded-none`,
  `cursor-default`…); a plain `<button>` looks as before.
- Geometry the application hears is labelled with the space it is in:
  `coordinate_space: "template_points"` on bounds events and
  `:template_points` on `GPUI.Transfer.Event` (was `window_native_pixels`). Template
  points are window points divided by the display's UI scale, the same at a scale of 1.

### Fixed

- An inspector target `#id`, as `aria_snapshot` writes ids, is the element with that id
  (it matched nothing); a target that matches nothing only because it kept its shell
  quotes (`'#search'`) says so and names the element it means without them.
- A copy shortcut (Ctrl/Cmd+C) that a text field handles reports the effect
  `copied to the clipboard` instead of `no effect: nothing handled`: the field copies
  without an app event, so the inspector now compares the clipboard around shortcuts.
- Inspector `select_option` (and `click` with `option:`) succeeds once the application
  has handled the change, whether or not the select then shows the option: for an
  option that starts an action and keeps the current value, `value` is the kept value
  and the effect's verdict says the application kept it (it used to fail with "rewrote
  or refused the input?"). It counts arrow presses past disabled options and refuses a
  disabled option with an error naming it. An open select's options are in the layout
  (role `option` inside the select, `selected` for the app's value, `enabled: false` for
  a disabled one), so `find`, `click` and `aria_snapshot` reach them.
- Compile errors in a heredoc `~GPUI"""` template (bad directives, unknown tags,
  duplicate attributes, undefined variables) point at their own line instead of the
  line above.
- An `img` (or a background) filling a `rounded-* overflow-hidden` element is clipped
  to its rounded corners, and `rounded-*` on an `img` rounds the picture.
- Wrapped text doesn't break next to no-break spaces or start a line with `·`, `•`
  or a dash.
- With the in-window menu bar (Windows, Linux) the content filled the whole
  window height below it, so its bottom was cut off by the menu bar's height;
  it now fills the area below the menu bar.
- Menu shortcuts no longer take chords a focused text field binds itself
  (select all, undo): inside the field the field's own binding wins.
- Application menus go away with the runtime that set them. They used to stay installed
  for the rest of the VM: on Windows and Linux, every window a later runtime opened
  showed the stopped runtime's menu bar at the top, and its shortcuts still sent that
  runtime's commands.
- Drop targets inside drop targets (rows in a card that also takes drops) report the
  innermost target under the pointer once per move, instead of each target in turn
  (two `phx-item-drag-over` events per move, the outer one last).
- Rebuilding the native library no longer crashes an app running from the same checkout:
  the new library is renamed into place instead of copied over the one the app mapped.

## 0.2.0-rc.1 - 2026-09-02

### Breaking changes

- Moved conventional controls and native loading into the separately installed
  `gpui_components` and `gpui_native` packages.
- `GPUI.Schema.registry/0` now contains only neutral core declarations;
  additional native declarations compose explicitly through immutable schema
  providers.
- Raw `ui_*` tags remain internal template syntax and must be authored through
  their public component builders.

### Added

- Added first-class application identity and typed icon metadata with
  deterministic process-wide conflict handling.
- Added bounded runtime information, rendered-tree formatting, and shared
  `GPUI.Tree` query functions for debugging and tests.
- Added focused examples for declarative events, supervised updates, controlled
  forms, multiple windows, BEAM inspection, image analysis, and supervised
  pipelines.

### Changed

- Consolidated renderer-independent application, session, snapshot, text,
  transfer, resource, accessibility, and style contracts in `gpui`.
- Reworked examples around distinct Elixir and OTP behavior and enforced
  readable explicit text contrast.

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
