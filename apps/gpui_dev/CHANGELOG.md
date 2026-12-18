# Changelog

## Unreleased

### Added

- The inspector's accessibility commands are tools: `a11y_audit` (findings with their
  rule, element and fix), `tab_order` (keyboard focus order, traps, hidden stops) and
  `announcements` (what live regions announced); `expect` takes `tab_order`, `a11y`
  and `announced`.
- The inspector's `drop_files` command is a tool: agents drop files onto an app as if
  dragged in from the file manager, and see which drop target took them.
- The inspector's `clock` command is a tool: agents pause, advance, finish or resume
  a running app's animations for stable screenshots.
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
