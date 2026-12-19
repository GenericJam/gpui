# Changelog

## 0.2.0-carascan.1 - 2026-12-19

### Added

- `UI.pan_zoom`: a controlled pan/zoom viewport around one content element, for a
  scanned page or an image. The wheel, trackpad and dragging pan it; a pinch,
  Ctrl/Cmd + wheel and a double-click (fitted view ↔ actual size) zoom it around the
  pointer, between `min_scale` and `max_scale`. `fit` (`contain`, `scale_down`, `width`,
  `none`) and `fit_padding` say what the fitted view shows. The view (`pan_x`, `pan_y`,
  `scale`) is the app's; `phx-change` sends `[pan_x, pan_y, scale, zoom]`. It reads as a
  group with its zoom (`"150%"`) as its value.
- `UI.input` `newlines={false}` (with `multiline`): a field that wraps but never takes
  a line break, for names and titles. Shift+Enter submits like Enter, and line breaks
  that arrive in pasted, dropped or composed text become spaces (a CRLF one space).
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
- `UI.select` options may set `disabled: true` (as a radio group's): the open list
  draws them greyed out, the arrow keys pass over them and a click or Enter doesn't
  choose them; they read as disabled to assistive technology.

### Fixed

- A controlled `UI.select` whose `phx-change` handler keeps its `value` (an option that
  starts an action, or a choice the app refuses) went on showing the chosen option in
  the field and checked in the list; it shows the app's value again once the view has
  rendered.
- A focused `UI.select` reads as focused in the inspector (`find`, `expect focused`),
  so `tab_order` and `a11y_audit` name it instead of reporting an unidentified stop.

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
