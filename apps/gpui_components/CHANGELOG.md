# Changelog

## Unreleased

### Added

- `UI.input` `multiline: true`: an always-editable wrapping field that grows from
  `min_lines` (default 1) to `max_lines` (default 4, at most 64) and then scrolls
  inside; Enter sends `phx-submit` and Shift+Enter inserts a newline
  (`submit_policy: "newline"` makes Enter insert one). `phx-change`, `phx-focus`,
  `phx-blur`, `focus_request` and `placeholder` work as on a single-line input; it reads
  as a multi-line text field with its value.
- `UI.select` `menu_width:`: the open list's width in template points, for options
  longer than the box (default `0.0`, the box's own width); scaled with the display's
  UI scale.
- Radio groups (`UI.radio_group`) check the next or previous enabled option with the
  arrow keys, wrapping and skipping disabled options.

## 0.2.0-rc.1 - 2026-09-02

### Breaking changes

- Extracted conventional controls from `gpui` into this separately installed
  package.
- Conventional declarations are exposed through `GPUI.Components.Schema` and
  compose explicitly with the neutral `gpui` schema for component native hosts.

### Added

- Added public declarative controls and shell components for actions, forms,
  navigation, overlays, status surfaces, collections, code, rich text, and
  virtualized content.
- Added accessible sidebar items, status items, separators, switches, sliders,
  radio groups, and focused component-gallery stories.
- Added inspectable component capabilities and typed component event contracts.

### Changed

- Switch, slider, and radio rendering now use package-owned native component
  implementations backed by the statically linked `gpui-component` host.
- Component styles preserve schema-owned layout and presentation values across
  the Elixir-to-native boundary.
