# GPUI Dev

A development server for [GPUI](https://github.com/elixir-crab/gpui) applications.
It lets an agent (or a person) launch your app, drive its windows with real input,
look at them, and read what the app printed — without anyone clicking around.

`mix gpui.server` serves, on `127.0.0.1` only:

- **`/mcp`** — a [Model Context Protocol](https://modelcontextprotocol.io) endpoint
  (Streamable HTTP). Agents launch, stop and restart apps, read their output, and
  use every inspector command: `aria_snapshot`, `find`, `click`, `fill`, `check`,
  `select_option`, `drag`, `drop_files` (files dragged in from outside the app, as from
  the file manager), `press`, `compose` (an input method's composition: marked text,
  commit, cancel, dead keys), `scroll` and `pinch` (trackpad panning and zooming,
  `UI.pan_zoom`), `swipe`, `long_press` and `touch` (trackpad swipes, press and hold, a
  finger on a touch screen), `minimize`, `restore`, `maximize`, `fullscreen` and
  `move_window` (the window's state, onto another display too), `scroll_to`, `expect`,
  `wait_for`, `menu`,
  `file_chooser`, `opened` (what the app opened with the system; a headless app opens
  nothing on the screen), `screenshot` (returned as an image), `clock` (pause, advance or
  finish animations), `ui_scale`, `text_scale` (bigger system text, simulated),
  `display_scale` (another display's DPI, simulated),
  `appearance` (light or dark, simulated), `clipboard`, `a11y_audit` (accessibility
  findings with their fix: names,
  labels, roles, states, keyboard reach, contrast), `tab_order` (the Tab and Shift+Tab
  focus order and its traps), `announcements` (what live regions told a screen reader),
  `perf` (frame times and memory growth since a mark), `record_start` / `record_stop`
  (what a person does in the window, as a replayable flow), `logs`, `eval`, and the rest
  (see the [inspector guide](https://hexdocs.pm/gpui/inspector.html)).
- **`/`** — a dashboard: running apps, launch/stop/restart, each window's screenshot
  or a live view, recent events, Logger messages and process output, and recent
  traces, each opening its step-by-step viewer.
- **`/stream?app=HANDLE&window=ID&fps=4`** — a window as a live
  `multipart/x-mixed-replace` PNG stream (open it in a browser or an `<img>`).

Everything goes through each app's inspector endpoint (`GPUI_INSPECT=1`), so it
behaves the same on macOS, Windows and Linux; nothing shells out to screenshot or
input tools. Screenshots and the live view need the app's native library built for
development (any `MIX_ENV` except `prod` and `release`), which is what `mix run`
gives you.

## Installation

Add it as a development dependency next to your GPUI dependency:

```elixir
def deps do
  [
    {:gpui_native, "== 0.2.0"},
    {:gpui_dev, "== 0.2.0", only: :dev, runtime: false},
    # Only for `mix gpui.server` (its HTTP server); smoke, monkey and record need none.
    {:bandit, "~> 1.5", only: :dev}
  ]
end
```

Bandit is an optional dependency of `gpui_dev`, so adding `gpui_dev` brings no HTTP
server into your app; `mix gpui.server` says so when it's missing.

With GPUI from a local checkout, depend on its `gpui_dev` the same way:
`{:gpui_dev, path: "../gpui/apps/gpui_dev", only: :dev, runtime: false}`. Then
`mix gpui.smoke`, `mix gpui.monkey`, `mix gpui.record` and `mix gpui.server` run in
your app's directory. Without the dependency they run from the GPUI checkout's root,
pointed at the app (`mix gpui.smoke APP/smoke --cwd APP`, `mix gpui.monkey APP`).

Your app needs nothing else: apps the server launches run with `GPUI_INSPECT=1`, and
`mix run` builds GPUI's native library in development mode, with window capture. To
drive an app you start yourself, run it with `GPUI_INSPECT=1` (or put
`config :gpui, inspect: true` in `config/dev.exs`); see "Turning it on" in the
[inspector guide](https://hexdocs.pm/gpui/inspector.html).

## Start the server

```bash
mix gpui.server                 # http://127.0.0.1:4050
mix gpui.server --port 0        # any free port
mix gpui.server --token SECRET  # fixed token (or GPUI_DEV_TOKEN); random per run otherwise
mix gpui.server --open          # also open the dashboard
```

It prints how to connect:

```text
GPUI dev server
  Dashboard: http://127.0.0.1:4050/?token=...
  MCP:       http://127.0.0.1:4050/mcp  (Authorization: Bearer ...)

Connect Claude Code:
  claude mcp add --transport http gpui http://127.0.0.1:4050/mcp --header "Authorization: Bearer ..."
```

and writes the same details (`url`, `mcp_url`, `dashboard_url`, `token`, `port`,
`os_pid`) to `server.json` in the `gpui/dev` user cache directory
(`~/Library/Caches/gpui/dev/server.json` on macOS, `~/.cache/gpui/dev/server.json`
on Linux, `%LOCALAPPDATA%\gpui\Cache\dev\server.json` on Windows), or to
`GPUI_DEV_SERVER_FILE` / `--file`. The file is readable only by you.

The token is the password for the run. A new token invalidates earlier MCP
configurations, so give a fixed one with `--token` or `GPUI_DEV_TOKEN` if you
don't want to re-add the server after every restart.

## Connect an agent

**Claude Code**

```bash
claude mcp add --transport http gpui http://127.0.0.1:4050/mcp \
  --header "Authorization: Bearer $GPUI_DEV_TOKEN"
```

**Any MCP client with Streamable HTTP**

```json
{
  "mcpServers": {
    "gpui": {
      "type": "http",
      "url": "http://127.0.0.1:4050/mcp",
      "headers": { "Authorization": "Bearer YOUR_TOKEN" }
    }
  }
}
```

The server speaks MCP protocol versions 2024-11-05 through 2025-11-25 and answers
every request with a JSON body.

## Tools

Host tools manage app processes:

| Tool | What it does |
| --- | --- |
| `apps` | Apps the server can drive: those it launched, and any other app running with `GPUI_INSPECT=1`. Each has a `handle`. |
| `launch` | Starts an app (`command`, default `mix run --no-halt`; `cwd`; `env`; `name`; `headless: true` for windows that never appear on screen or take the user's mouse and keyboard) with inspection on, waits until it can be driven, and captures its stdout/stderr. |
| `stop` | Asks the app to stop, then kills it after 5 s. |
| `restart` | Stops and starts it again with the same command. |
| `output` | Captured stdout/stderr; pass the returned `next` as `since` to read only newer lines. When the app crashed, also `crash` (below). |

Without an `app` argument, `stop`, `restart` and `output` act on the most recently
launched app that is still running, or else the most recently launched one.

Every inspector command of the running app is also a tool, described by the app
itself, with an extra optional `app` argument (a handle, an OS pid, or part of the
app module's name; default: the most recently started app). `screenshot` without a
`path` returns the PNG as image content. An app's failure comes back as a tool error
carrying its message.

A typical session:

```text
launch {"cwd": "/path/to/app", "headless": true, "env": {"MY_APP_DATA_DIR": "/tmp/scratch"}}
aria_snapshot {}                      # what is on screen, with #ids to target
fill {"target": {"role": "textbox", "name": "Title"}, "text": "Invoice 8"}
file_chooser {"paths": ["/tmp/scratch/invoice.pdf"]}   # before the click that asks
click {"target": "save"}
expect {"target": "status", "text": "Saved"}
screenshot {}
stop {}
```

Actions wait until their target can take the input, then report what the app did
with it; `expect` retries until its condition holds. Inputs change the app's real
data, so point it at scratch folders through `env`.

After editing Elixir code, the app's own or a dependency it uses by path (GPUI itself),
`reload` loads it into the running app. Native (Rust) changes need `restart`; `reload`
says so with `restart_required: true`.

### When an app crashes

When a launched app exits with a non-zero status it wasn't asked for, `output` (and
`apps`' entry for it) carries `crash`:

- `exit`: the status, or the signal that killed it (`signal SIGSEGV (11)`; an exception
  code on Windows);
- `summary` and `reports`: what GPUI's native library reported as it died, a panic's
  message, location and thread or a fatal signal's thread, each with its backtrace;
- `files`: the same reports as files (`GPUI_CRASH_DIR`, by default the server's
  `gpui/crashes` cache directory for apps it launches, `<temp dir>/gpui-crashes`
  otherwise, named `gpui-crash-<os pid>-...txt`);
- `system_report`: macOS's own crash report (`~/Library/Logs/DiagnosticReports/*.ips`,
  written a few seconds after the crash, so it may appear on a later `output`), or `hint`
  for Linux's `coredumpctl`;
- `trace`: when a trace was recording, its last finished step and the trace's
  `index.html`, written again with everything it recorded.

The output ends with the same as `--- crash: ...` lines.

## Traces and flows

`trace_start`, `trace_stop` and `run_flow` are tools like the other inspector
commands (see "Tracing" and "Flows and smoke tests" in the
[inspector guide](https://hexdocs.pm/gpui/inspector.html)):

```text
trace_start {"name": "save profile"}  # every tool call from here is a recorded step
fill {"target": "display-name", "text": "Grace Hopper"}
click {"target": "save"}
expect {"target": {"text": "Saved", "exact": true}, "visible": true}
expect {"screenshot": "profile-saved", "mask": ["last-login"]}  # looks like its baseline
trace_stop {}                         # {dir, steps, failed, index, flow, video, notes}
perf {"mark": "warm"}                 # then act; perf {"since": "warm"} or:
expect {"perf": {"since": "warm", "max_frame_ms": 50, "memory_growth_mb": 20}}
run_flow {"path": "/path/to/dir/flow.json"}   # {passed, failed: {index, cmd, error}, health}
```

`trace_stop` writes `index.html`, a viewer of every step with its before/after
screenshots, arguments, result or error, logs and the frames it drew, and `flow.json`,
the steps worth replaying; its `notes` say what the flow left out (`eval` steps, unless
`trace_start {"keep_eval": true}`) and which targets use ids that look generated, with a
role-and-name target to use if they change between runs (`{"stable_targets": true}`
writes those into the flow). `trace_start {"video": true}` also records the window as
`video.png`, an animated PNG the viewer plays beside the steps. The dashboard's Traces
list shows the traces recorded through the server (and any in the default
`gpui/traces` cache directory); each opens its viewer at
`/traces/ID/index.html`, also while it is still recording. The dashboard's own
polling and live view never become steps of a trace.

## Smoke tests: `mix gpui.smoke`

Save the flows worth keeping in `smoke/` and replay them all against a fresh app:

```bash
mix gpui.smoke                                   # smoke/*.json, app started with `mix run --no-halt`
mix gpui.smoke smoke/save_profile.json --headless
mix gpui.smoke --command "mix run --no-halt priv/app.exs" --env MY_APP_DATA_DIR=/tmp/scratch
mix gpui.smoke --retries 1 --junit _build/smoke.xml --fail-fast
mix gpui.smoke --endpoint /path/to/endpoint.json # an app already running with GPUI_INSPECT=1
mix gpui.smoke --headless --update-screenshots   # rewrite screenshot baselines that changed
mix gpui.smoke --jobs 4                          # four headless instances at once
```

It launches the app as the `launch` tool does (inspection on; `--headless` adds
`GPUI_HEADLESS=1`), waits until it can be driven, replays each flow and stops the app.
A flow fails at its first failing step, reported with its number, command and error,
or when the app's health (compared before and after each flow) shows a runtime process
that died or restarted or an error logged meanwhile. Each flow is traced under
`--artifacts-dir` (default `_build/gpui_smoke/<flow>-<hash of its file>/`); traces of
failures are kept and printed, passing ones removed. A launched app that died during a
flow is restarted for the next. The exit status is non-zero when any flow failed.
`mix help gpui.smoke` lists every option.

`--jobs N` launches N headless instances and hands each the next flow as it finishes
one. Every instance has data of its own: `GPUI_SMOKE_DATA_DIR`, the XDG data, config,
cache and state directories and `TMPDIR` point under `<artifacts>/jobs/<n>/`, and
`GPUI_SMOKE_JOB` is its number; have the app keep its files there (through `--env` or
its own config) so instances don't share them. Each flow's line names its job (`✓ [2]
save profile`), the summary has a job column, and the run fails when any flow failed.

A flow's `expect` with `screenshot` compares the window (or a `target`) with a
baseline image in the app's `test/screenshots/<name>-<darwin|linux|windows>.png`
(`<name>-<platform>@2x.png` on a 2× display; see "Screenshot comparison" in the inspector guide). The first run writes a missing
baseline and fails; a mismatch fails with the baseline, the capture and a diff image
shown side by side in the flow's kept trace. After an intended visual change,
`--update-screenshots` rewrites the baselines that no longer match; review and commit
them.

## Recording a session: `mix gpui.record`

Record yourself using the app and get a flow to keep as a smoke test:

```bash
mix gpui.record --out smoke/save_profile.json   # launches the app in a visible window
mix gpui.record --app MyApp                     # an app already running with GPUI_INSPECT=1
```

Clicks, double and right clicks, drags, wheel turns, typing (one `fill` per input with
what it ended up showing), other keys, choices in selects, files dropped in and answers
to system file dialogs become steps targeting the element's `#id`, else its role and
name, else its text. Stop with Enter, Ctrl-C or by closing the app; the flow is written
as it grows, and an app it launched stops with it. Agents have the same as the
`record_start` / `record_stop` tools (see "Recording a person's session" in the
inspector guide). Recording needs a visible window: a headless app gets no real input.

For an app whose tests are ExUnit, `mix gpui.gen.flow_test smoke/save_profile.json`
writes the flow as an ExUnit test (`test/e2e/save_profile_test.exs`) that starts the app
and drives the same steps through `GPUI.Inspector`, each `expect` an assertion; run it
with `GPUI_HEADLESS=1 mix test --only e2e`. See "As an ExUnit test" in the inspector
guide.

## Monkey testing: `mix gpui.monkey`

```bash
mix gpui.monkey                                  # this app, headless, 5 minutes
mix gpui.monkey examples/notes --duration 30s --seed 42
mix gpui.monkey --jobs 4 --exclude "Delete" --exclude "/^danger-/" --window 1
```

It picks random elements from the app's accessibility tree and random actions (clicks,
random text with unicode and right-to-left scripts, keys such as Tab, Escape and Enter,
scrolls, drags, window resizes) and checks the app's health after every step. It stops
at the first error logged, app exit (with the crash details above), dead runtime
process or command that never returned, and prints the seed and the failing step.
Under `--out` (default `_build/gpui_monkey/seed-<seed>/`) it always writes a trace
(`trace/index.html`) and `flow.json`, the steps that did something up to the failing
one: `mix gpui.smoke flow.json --headless` replays it, and the same `--seed` repeats
the run (the printed commands carry the run's `--command`, `--env` and `--exclude`).
`--exclude` also matches a select's options by value or label (`--exclude Webcam`):
the run never chooses them, and types and presses no keys into that select. `mix help
gpui.monkey` lists every option.

## Apps not started by the server

Any GPUI app started with `GPUI_INSPECT=1` shows up in `apps` and the dashboard;
its handle is its OS pid. `stop`, `restart` and `output` only apply to apps the
server launched.

## Notes

- Apps launched by the server are stopped when the server shuts down normally. If
  the server is killed, they keep running; stop them yourself.
- The `launch` command line is split like a shell would split it, but it is not run
  by a shell: no pipes, redirection or variable expansion. Use `env` for variables.
