# gpui-component (patched copy)

gpui-component's `crates/ui` at revision
[`5c5eb1db04dc1146bdec903a8ac74407bd6c2098`](https://github.com/longbridge/gpui-component/tree/5c5eb1db04dc1146bdec903a8ac74407bd6c2098/crates/ui),
the revision the manifests and `Cargo.lock` pin, substituted for the git crate through
`[patch."https://github.com/longbridge/gpui-component"]`. It builds against the patched
`../gpui` like everything else. Apache-2.0, as upstream. Re-syncing: `../README.md`.

It exists so the text caret and gpui-component's own transitions follow
`gpui::animation_clock` (`GPUI.Inspector.clock`). Its animations drawn with gpui's
animation element (spinner, skeleton, progress, dialog, sheet, tabs, notification
slide-in, switch and checkbox motion) follow the clock through `../gpui` already.

Changes from upstream (each marked `// GPUI-ELIXIR PATCH:`):

- `src/input/blink_cursor.rs`: `BlinkCursor::visible` asks `animation_clock::caret()`:
  hidden, or steady while time stands still, else blinking as before.
- `src/switch.rs`, `src/checkbox.rs`, `src/progress/progress.rs`,
  `src/progress/progress_circle.rs`, `src/sidebar/mod.rs`, `src/root.rs` (dialog close),
  `src/notification.rs` (dismissal): the timer that ends a transition is
  `animation_clock::transition_timer`, so it ends on clock time (at once when finished).
  A notification's 5 s auto-hide is `animation_clock::timer`: it stands still with the
  clock.
- `src/scroll/scrollbar.rs`: the scrollbar's fade-out reads `animation_clock::now()` (its
  `Instant` is the clock's) and requests no frames while time stands still; a finished
  clock has completed the fade (the idle appearance; dragging, hovering the bar and
  always-shown scrollbars as before); the drag throttle stays on real time.
- `src/radio.rs`: `Radio::focus_handle` makes the radio track its group's handle, so the
  group can move the focus with the check.
- `src/button/button.rs`: `Button::focus_handle` makes the button track a handle the app
  keeps (registered under the button's id), so the inspector can focus it and identify it
  as a Tab stop; `Button::accessibility_id` sets its accessibility id; `Button::observer`
  draws an element over the button that isn't its content (an icon button stays one).
- `src/dialog/dialog.rs`: `Dialog::close_button_identity` gives the close button an
  accessibility id and a focus handle the app keeps; `Dialog::observers` draws elements
  over the dialog's panel and its close button, where `gpui_nif` records them for the
  inspector (the dialog as a node of its own, the close button as `<id>-close`).
  `Dialog::centered` keeps the panel in the middle of the window and inside it, its
  minimum size included. A shadow in the dialog's style (`shadow-none`) stays; upstream's
  animation put its own over it.
  `Dialog::body_focus` is the content's focus handle, which has the focus while no control
  in the dialog does: a press on the panel's title or padding focuses it, not the panel,
  and it takes the focus back when nothing in the window has it.
- `src/root.rs`: `Root::close_dialog` lets go of a focus inside the closed dialog when there
  is no earlier one to restore, so Tab works again in the window.
- `src/list/delegate.rs`, `src/list/list.rs`, `src/searchable_list/adapter.rs`:
  `ListDelegate::is_item_enabled` (the searchable list's answer is its item's
  `disabled()`): the arrow keys pass over a disabled item, Enter and a click don't
  confirm it, and its row reads as disabled to assistive technology. Upstream only greys
  it out.
- `src/theme/mod.rs`, `src/searchable_list/item.rs`, `src/menu/menu_item.rs`,
  `src/combobox.rs`: options and menu items are drawn in the popover's text colour, and
  the option the pointer or keyboard is on in `Theme::option_highlight_foreground` when
  that is set. Upstream draws them in the window's `foreground` (the default themes'
  popover text is the same colour). Text typed in a combobox's search field is drawn in
  `Theme::popup_search_foreground` when that is set, else in the inherited colour as
  upstream.
- `src/native_menu/mod.rs`: `native_menu::set_drawn_menus(true)` makes
  `NativeMenu::show` (a text field's context menu) draw the menu in the window, as
  upstream does on Linux, on every platform. macOS's `popUpMenuPositioningItem` and
  Windows' `TrackPopupMenu` run modal loops that block the app until a person dismisses
  the menu, which a headless window or an agent driving it through GPUI.Inspector never
  does; `gpui_nif` turns it on for headless apps and once the inspector is on.
- `src/menu/popup_menu.rs`, `src/menu/mod.rs`: `menu::observe_menus` installs an
  observer a popup menu calls as it renders itself and each item (`MenuPart`); the
  element it returns is added inside, where `gpui_nif` records the menu and its items'
  bounds, roles and names for the inspector.
- `src/input/state.rs`: `replace_and_mark_text_in_range` takes the new selection
  (UTF-16 code units of the marked text, as macOS and Windows input methods and
  `GPUI.Inspector.compose` give it) within the marked text, placed from where it starts.
  Upstream converted it against the whole document and added the replaced range's end
  to its end, so composing `に` after `ab` with the caret at its end put the caret at
  byte 3, inside `に`. `copy` and `cut` are no-ops when `self.masked` is true (leaving
  both the clipboard and field text untouched), and the built-in context menu disables
  Cut and Copy for masked inputs. Unit-tested in `gpui_nif`
  (`src/element/component/form.rs`).
- `src/input/a11y.rs` (new), `src/input/mod.rs`, `src/input/state.rs`,
  `src/input/input.rs`: expose AccessKit `Role::TextRun` children (one per logical
  paragraph, with UTF-8 `character_lengths` counting CRLF as a single 2-byte character;
  positions, widths and word starts omitted) and `TextSelection` for non-password text
  inputs while `window.is_a11y_active()`. Masked inputs and `Role::PasswordInput`
  return none. `accesskit_atspi_common` 0.18.1 only registers AT-SPI `Text` on nodes
  that support text ranges (#108). `InputA11yText::write_to` returns the emitted run
  node ids; `position_to_byte_offset` and `text_selection_to_byte_offsets` map run and
  character positions back to clamped UTF-8 byte offsets without splitting CRLF.
  `InputState::set_a11y_text_selection` updates the selection while preserving
  direction (ignored if masked or if an endpoint node id is unknown).
  `InputState::set_a11y_value` propagates `Action::SetValue` through `replace_all`
  (validation, undo history, and `InputEvent::Change`, ignored when disabled or
  masked). `Input::render` registers `Action::SetTextSelection` (and `Action::SetValue`
  when enabled) alongside the synthetic text runs, skips `.role(Role::GenericContainer)`
  (which panics in gpui debug builds and is filtered out by `a11y_role()` anyway), and
  `gpui_nif`'s `src/element/component/form.rs` does the same on its outer accessible
  wrapper (where `Input` itself has `Role::GenericContainer`). Unit-tested in
  `gpui_nif` (`src/element/component/form.rs`).
- `src/sidebar/mod.rs`: `Sidebar::list_state` takes the state of the list the groups are
  drawn in from the caller, so `gpui_nif` can scroll a group into view and record the
  sidebar's scroll position for the inspector; `Sidebar::underlay` draws an element first
  inside the sidebar, where `gpui_nif` records it.
- `Cargo.toml`: workspace inheritance replaced by the values the gpui-component workspace
  gave (`edition`, `[workspace.lints]`, dependency versions and features; its sibling
  crates as `git = "https://github.com/longbridge/gpui-component"` at the pinned `rev`,
  Zed's as `git = "https://github.com/zed-industries/zed"`); `deprecated` lints allowed
  (as a path dependency its warnings would show in every build); dev-dependencies dropped;
  `publish = false`, no `readme`.

Not routed through the clock: hover and tooltip delays, the clipboard button's feedback,
list and auto-scroll timers, syntax highlighting budgets.
