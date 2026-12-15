# Inspecting a running app

`GPUI.Inspector` looks at and drives a running application the way a person would,
which tests can't: where every element and text run is on screen, what is under a
point, screenshots, and real pointer, key and typing input dispatched into the window.
Input goes through the window's own hit testing, drag threshold, drop targets and
focused input, and does not depend on which window has focus, so an agent (or you, from
a terminal) can reproduce "dragging this doesn't work" exactly — and every action says
what it changed.

## Turning it on

Start the application with `GPUI_INSPECT=1` (or `config :gpui, inspect: true` in a dev
config):

```sh
GPUI_INSPECT=1 mix run --no-halt
```

Each runtime then records its windows' layout every frame and opens a local endpoint
(127.0.0.1, a random port and token, written owner-only to
`<user cache>/gpui/inspect/<os pid>-<n>.json` and removed when the app stops). Without
the variable nothing is recorded or opened. `GPUI_INSPECT_FILE=<path>` writes the endpoint file there instead,
for a test harness that started the app and needs to find it. Inside the app's node, `GPUI.Inspector`
works either way: the first layout request turns recording on.

## From a terminal

In the application's project:

```sh
mix gpui.inspect find grip                  # elements whose id, label or text contains "grip"
mix gpui.inspect at 1300 271                # what is under a point, topmost first
mix gpui.inspect drag grip-3 row-5          # where it dropped, or why not
mix gpui.inspect click "Save as PDF…"       # by id, accessibility label, text, or X,Y
mix gpui.inspect type "invoice" --into library-search
mix gpui.inspect wait_for "Saved" --timeout 5000
mix gpui.inspect screenshot /tmp/app.png
mix gpui.inspect tree                       # rendered tree with bounds and events
mix gpui.inspect events 20                  # the last events the app handled
```

Output is JSON. `mix help gpui.inspect` lists every command.

`mix gpui.inspect` loads the project's dependencies like any Mix task, compiling stale
ones first. While you are editing GPUI itself that rebuilds the native library under the
running app, which crashes it; skip the check instead:

```sh
mix do deps.loadpaths --no-deps-check + gpui.inspect layout
```

### What an action did

`click`, `drag`, `move`, `down`, `up`, `scroll`, `key` and `type` wait for the app to
settle, then report the events it handled and an `effect`:

```json
{"handled": 1, "assigns_changed": ["screen"], "redrawn": true, "verdict": "changed state"}
```

`no effect: nothing handled` means the input reached nothing that answers it — the usual
sign of a wrong target, a disabled control or a missing handler.

A drag also reports an `outcome`, which is usually the diagnosis:

- `dropped on row-5 (after)`;
- `ended without a drop: last over row-5 (after), released over list, which is no drop target`
  (the release landed in a gap between targets);
- `no drag started: nothing under the press is a drag source (top: row-3)`.

`at` answers per interaction (`click`, `drag_source`, `drop_target`, `pointer`, `focus`,
`scroll`) which element a press, drag or drop at that point reaches.

### Typing

`type TEXT` types into the focused input, one character at a time with the app handling
each, as a person types; `--into TARGET` clicks the target first. `key` sends one
keystroke (`enter`, `backspace`, `ctrl-a`, `cmd-s`) through the window's key bindings.

### Waiting

`settle` returns once the app has no queued work and has drawn its last change.
`wait_for QUERY` polls the layout until something matching appears (`--gone`:
disappears), failing after `--timeout` milliseconds (default 5000).

### The application itself

- `logs [--since MARK] [--level warning]`: recent `Logger` messages; `mark` returns a
  mark to read from, so `mark`, act, `logs --since` shows what one action logged.
- `health`: whether the runtime, session and display are alive, their queues and memory,
  logged errors and warnings, and whether the display is in step with the runtime.
- `attest`: whether every loaded module matches its compiled file (stale code shows up
  in `stale`).
- `reload`: recompiles edited project code into the running app and redraws, reporting
  compiler diagnostics.
- `eval CODE`: evaluates Elixir in the app with `runtime` bound.
- `dialogs`: open dialogs with their titles and buttons.
- `capabilities`: the commands, the platform, and whether screenshots and input work.

### Screenshots

`screenshot PATH` writes a PNG of the window. X11 windows are read directly; elsewhere
the platform's own tool captures the window's screen rectangle (`screencapture` on
macOS, PowerShell on Windows, `grim` on Wayland), so the window must be visible there.

## From Elixir

```elixir
runtime = hd(GPUI.Inspector.runtimes())
GPUI.Inspector.layout(runtime)
GPUI.Inspector.drag(runtime, "grip-3", {640, 410}, steps: 20)
GPUI.Inspector.key(runtime, "cmd-s")
```

## What is visible

Layout covers every element, text run and image, and the controls of `GPUI.UI`
(buttons, inputs, checkboxes, selects, comboboxes, switches) by their `id`. Elements
without an `id` carry `index`, their position in the rendered tree, and text runs carry
their `text`, so `find` and targets work by what is written on screen. Coordinates are
window points from the content's top-left; `order` is the paint order, later drawn over
earlier.

## The endpoint protocol

One JSON object per line each way, for tools that are not Mix:

```text
{"token": "...", "cmd": "drag", "args": {"from": "grip-3", "to": [640, 410]}}
{"ok": true, "result": {"outcome": "dropped on row-5 (after)", ...}}
```

See `GPUI.Inspector.Server` for the commands and their arguments.
