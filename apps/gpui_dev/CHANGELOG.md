# Changelog

## Unreleased

### Added

- The inspector's `compose` command is a tool: agents compose text in an input as an
  input method (IME) does, marked text, its commit or cancel, and dead keys, and see
  when the app hears it. (#56)
- `mix gpui.monkey --setup FLOW.json` (repeatable) replays flows on each instance once
  it is up, before the first random step, to put test data in place (`eval` steps) or
  start from a screen. A setup flow that fails stops the run, naming its failing step;
  the written `flow.json` begins with the setup steps and the reproduce command carries
  `--setup`. (#72)
- The README and the inspector guide say how to run `mix gpui.smoke`, `gpui.monkey`,
  `gpui.record` and `gpui.server` from an application's directory (`gpui_dev` as a
  development dependency, `path:` for a GPUI checkout) or from the checkout. (#72)
- `mix gpui.smoke` writes `ARTIFACTS/coverage.json` (what the flows exercised on every
  instance, merged: handlers never reached, elements never acted on, views never
  rendered) and prints its summary line; `mix gpui.monkey` prints its trace's. Both take
  `--cover` for Erlang `:cover` line coverage of the app's modules. (#61) An instance
  `mix gpui.smoke` restarts after it died collects again from its restart, and its
  report is merged; a run that collects nothing removes a previous run's
  `coverage.json`. (#96)
- Tools for the window's state, `minimize`, `restore`, `maximize`, `unmaximize`,
  `fullscreen`, `move_window`, `displays` and `display_scale` (#57), and for gestures,
  `swipe`, `long_press` and `touch` (#58).

### Changed

- Behaviour change: `mix gpui.smoke` stops a step still running after `--step-timeout`
  (default 60000 ms; a step whose own `timeout` is longer gets that plus 5 s) and fails
  its flow, naming the step. A step that never returned (an `eval` waiting forever)
  used to hang the run without output for up to ten minutes; a step that legitimately
  takes longer than a minute now needs `--step-timeout`. (#65)

### Fixed

- `mix gpui.smoke` accepts repeatable `--secret FIELD` (reading `GPUI_SECRET_<FIELD>`)
  and `--secret FIELD=VALUE` options for replaying flows with masked input placeholder
  steps without echoing secrets in errors; secrets are never written to failure traces,
  summary output, or JUnit XML, and MCP replies from `mix gpui.server` never leak masked
  input values. (#127)
- Killing a launched app that didn't stop when asked signals its processes by pid with
  the operand after `--`, and never the server itself, pid 1 or anything that isn't a
  pid (the endpoint file names the app's pid). Without `--`, Ubuntu 24.04's procps
  `kill` reads `-TERM -1443247` as `kill(-1)`, every process the user owns: the test app
  that signals its own process group did exactly that, which stopped CI's runner
  mid-run; it now runs `kill -s TERM -- -PGID`, and only for the group it leads. (#83)

## 0.2.0-carascan.1 - 2026-12-19

### Changed

- `mix gpui.monkey --jobs N` launches the first instance alone and the rest once it is
  up (as `mix gpui.smoke --jobs` does), so instances of a stale build no longer all
  consolidate protocols at once and fail with "could not write consolidated/*.beam".
  Every job runs at once even when there are more jobs than schedulers. (#37)
- Bandit is an optional dependency: an app depending on `gpui_dev` gets no HTTP server
  (Bandit, Thousand Island) unless it adds `{:bandit, "~> 1.5", only: :dev}` for
  `mix gpui.server`, which says so when it's missing. Smoke, monkey and record need none.
- `mix gpui.monkey --exclude` also matches a select's options, by value or label: the
  run never chooses them and types or presses no keys into such a select (it chooses
  its other options with `select_option`). A key with no target never goes to an
  excluded element that has focus (only Enter and Space were held back).
- The monkey's reproduce commands carry the run's `--command` and `--env` (and the
  monkey's `--exclude` and `--window`), quoted for the shell.
- A launched app's `crash` says when the fatal signal was sent by another process
  (`sent_by`, and a summary saying it was no crash in the app's code).

### Fixed

- `mix compile` in `apps/gpui_dev` (and the other apps) of a fresh checkout compiles:
  the sibling's `hex:` option, needed only by `mix hex.build`, made Mix leave out
  `gpui`'s own dependencies (SafeRPC, Phoenix LiveView) there.

### Added

- A launched app that exits cleanly before it opens its endpoint while another copy runs
  in the same directory (an app that allows one instance hands off to its running copy
  and exits) says so: `launch` fails with `the launched process … exited; endpoint …
  belongs to pid …, which is still running`, the app's info carries `handoff` (that
  copy's pid, app and endpoint file), and tools aimed at the exited app name that copy
  instead of only saying it exited. A crash or non-zero exit is reported as one.
- The `pinch` tool (a trackpad pinch on a target) and `scroll`'s `modifiers`, to zoom
  and pan a `UI.pan_zoom` as with a trackpad.
- `mix gpui.record` launches the app in a visible window (or attaches to a running one)
  and writes what you do in it as a flow, saved as it grows, until Enter, Ctrl-C or
  the app closing; an app it launched stops with it, however it ends. `record_start` /
  `record_stop` are tools.
- `mix gpui.monkey [APP_DIR] --duration 5m --seed N` drives the app headless with seeded
  random input from its accessibility tree (clicks, unicode text, keys, scrolls, drags,
  window resizes), checks its health after every step and stops at the first logged
  error, app exit (with the launcher's crash details), dead process or hung command. It
  always writes a trace and a `flow.json` that replays the run up to the failing step,
  and prints the seed and that step. `--jobs`, `--window`, `--exclude`, `--max-steps`.
- `mix gpui.smoke --jobs N` replays flows on N headless instances at once, each with
  its own data directories (`GPUI_SMOKE_DATA_DIR`, XDG directories, `TMPDIR`,
  `GPUI_SMOKE_JOB`); lines and the summary name the job, and the run fails when any flow
  failed.
- When a launched app dies, `output` (and its entry in `apps`) carries `crash`: the exit
  status or signal, the native panic or fatal signal GPUI reported with its thread and
  backtrace, the crash report files, macOS's DiagnosticReports file or a Linux
  `coredumpctl` hint, and the last step of a trace it was recording (whose viewer is
  written again); the output ends with a summary. Launched apps write crash reports to
  the server's `gpui/crashes` cache directory unless their `env` sets `GPUI_CRASH_DIR`.
- The inspector's `perf` command is a tool (frame times and memory since a mark;
  `expect` takes `perf`), and `trace_start` takes `video` for an animated PNG of the
  window beside the trace's steps.
- The inspector's accessibility commands are tools: `a11y_audit` (findings with their
  rule, element and fix), `tab_order` (keyboard focus order, traps, hidden stops) and
  `announcements` (what live regions announced); `expect` takes `tab_order`, `a11y`
  and `announced`.
- The inspector's `drop_files` command is a tool: agents drop files onto an app as if
  dragged in from the file manager, and see which drop target took them.
- The inspector's `clock` command is a tool: agents pause, advance, finish or resume
  a running app's animations for stable screenshots.
- The inspector's `ui_scale`, `text_scale`, `appearance` and `clipboard` commands are
  tools: agents set the app's UI scale, simulate a bigger system text size or the
  system switching between light and dark (the computer's settings untouched), and put
  text on the app's clipboard or read what it copied.
- Added `mix gpui.server`, a local development server that agents connect to over
  the Model Context Protocol (`/mcp`, Streamable HTTP, bearer token). Agents can
  launch, stop and restart GPUI apps, read their captured output, and use every
  inspector command of a running app as a tool, with screenshots returned as
  images.
- Added a dashboard at `/` listing running apps with launch, stop and restart
  controls, each window's screenshot or live view, recent events, logs and
  process output, and a live window stream at `/stream`.
- The server prints the `claude mcp add` command and a generic MCP configuration
  on start, and writes its URL and token to a connection file agents can read.
- `launch` takes `headless: true` (sets `GPUI_HEADLESS=1`): the app's windows never
  appear on screen or take the user's mouse and keyboard while an agent drives it.
  `restart` keeps it.
- Added `mix gpui.smoke`: launches the app (or attaches to a running one),
  replays recorded flows (`smoke/*.json` by default) through its inspector,
  checks the app's health around each, and exits non-zero on a failure naming
  the failing step. Retries, JUnit output, `--fail-fast`, `--headless` and a
  kept trace of each failing flow.
- The dashboard lists recent traces (`trace_start` / `trace_stop` / `run_flow`
  through the server, or in the default traces directory) and serves each
  trace's viewer and screenshots at `/traces/ID/index.html`. Its own polling
  and live view stay out of traces.
- `mix gpui.smoke --update-screenshots` rewrites the baselines of screenshot
  expectations (`expect` with `screenshot`) that no longer match, or are missing,
  instead of failing.
