# Changelog

## Unreleased

### Added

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
