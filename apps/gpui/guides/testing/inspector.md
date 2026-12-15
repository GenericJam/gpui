# Inspecting a running app

`GPUI.Inspector` looks at and drives a running application the way a person would,
which tests and screenshots can't: where every identified element is on screen, what
is under a point, and real pointer and key input dispatched into the window. Input goes
through the window's own hit testing, drag threshold and drop targets, and does not
depend on which window has focus, so an agent (or you, from a terminal) can reproduce
"dragging this doesn't work" exactly.

## Turning it on

Start the application with `GPUI_INSPECT=1` (or `config :gpui, inspect: true` in a dev
config):

```sh
GPUI_INSPECT=1 mix run --no-halt
```

Each runtime then records its windows' layout every frame and opens a local endpoint
(127.0.0.1, a random port and token, written owner-only to
`<user cache>/gpui/inspect/<os pid>-<n>.json` and removed when the app stops). Without
the variable nothing is recorded or opened. Inside the app's node, `GPUI.Inspector`
works either way: the first layout request turns recording on.

## From a terminal

In the application's project:

```sh
mix gpui.inspect find grip                  # elements whose id or label contains "grip"
mix gpui.inspect at 1300 271                # what is under a point, topmost first
mix gpui.inspect drag grip-3 row-5          # where it dropped, or why not
mix gpui.inspect click "Save as PDF…"       # by id, accessibility label, or X,Y
mix gpui.inspect tree                       # rendered tree with bounds and events
mix gpui.inspect events 20                  # the last events the app handled
```

Output is JSON. `mix help gpui.inspect` lists every command.

A drag reports an `outcome`, which is usually the diagnosis:

- `dropped on row-5 (after)`;
- `ended without a drop: last over row-5 (after), released over list, which is no drop target`
  (the release landed in a gap between targets);
- `no drag started: nothing under the press is a drag source (top: row-3)`.

`at` answers per interaction (`click`, `drag_source`, `drop_target`, `pointer`, `focus`,
`scroll`) which element a press, drag or drop at that point reaches.

## From Elixir

```elixir
runtime = hd(GPUI.Inspector.runtimes())
GPUI.Inspector.layout(runtime)
GPUI.Inspector.drag(runtime, "grip-3", {640, 410}, steps: 20)
GPUI.Inspector.key(runtime, "cmd-s")
```

## What is visible

Layout covers elements with an `id` (give interactive elements one; most features
require it anyway). Coordinates are window points from the content's top-left; `order`
is the paint order, later drawn over earlier. Components without a container `id` (text
runs, images) appear in `tree` but have no bounds.

## The endpoint protocol

One JSON object per line each way, for tools that are not Mix:

```text
{"token": "...", "cmd": "drag", "args": {"from": "grip-3", "to": [640, 410]}}
{"ok": true, "result": {"outcome": "dropped on row-5 (after)", ...}}
```

See `GPUI.Inspector.Server` for the commands and their arguments.
