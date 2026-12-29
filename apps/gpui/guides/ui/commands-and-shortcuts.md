# Commands and keyboard shortcuts

GPUI windows can bind application-owned command IDs to keyboard shortcuts. A
command uses the same event ID as a button or menu action, so the
root view keeps one handler regardless of how the user invokes it.

## Declare window shortcuts

Declare shortcuts next to the window rather than inside transient rendered
controls:

```elixir
window "Repository" do
  size(1200, 760)
  shortcut("reload_repository", "primary-r")
  shortcut("focus_repository_filter", "primary-f")
  root(MyApp.RepositoryView, filter: "", filter_focus_request: 0)
end
```

`primary` means Command on macOS and Control on other platforms. `ctrl`, `alt`,
and `shift` may also be combined, for example `primary-shift-k`. The key is one
lowercase letter or digit, or one of `up`, `down`, `left`, `right`, `home`,
`end`, `pageup`, `pagedown`, `delete`, `backspace`, `space`, `enter`, `escape`, and
`f1` through `f12`. Each window supports at
most 64 commands, and command IDs and shortcuts must be unique.

## Plain-key commands

A shortcut without `primary`, `ctrl`, or `alt` is a plain-key command, for
keyboard-driven surfaces such as a page grid or a canvas:

```elixir
shortcut("rotate_selected", "r")
shortcut("delete_selected", "delete")
shortcut("extend_selection_down", "shift-down")
```

Plain keys belong to whichever control handles them first. A plain-key command
does not fire while an editable text input or a `<text_surface>` has focus, or when a focused control
resolved the key to one of its own actions (for example arrow navigation in an
open menu). Space and Enter stay with a focused button or other activatable control
(a `UI.button`, a checkbox, a radio, a closed select or combobox) unless the command has
`priority: :window`. All this holds in the items of a list, table or tree too. One Esc does one thing: a showing
tooltip only hides; else a `priority: :window` Esc command runs; else the focused
control's own Esc (closing its menu or dialog); else an Esc command runs; and only
when nothing handled it does Esc release the keyboard focus.

Command definitions are renderer-independent window metadata. They cross local
and remote display boundaries with the rest of the snapshot while native GPUI
performs platform keystroke matching.

## Held keys

A key held down repeats at the system's key-repeat rate (after a delay, about 30
times a second). Each command says what the repeats do with `repeat:`:

```elixir
shortcut("scan", "space")                      # once per press (the default for space)
shortcut("next_page", "right")                 # repeats while held (the default)
shortcut("previous_page", "left", repeat: false)
shortcut("confirm_all", "enter", repeat: true)
```

With `repeat: true` the command runs again for every repeat, and those command
events carry `value: %{repeat: true}` (the first press has no `value`), so a view
can tell a held key from a new press:

```elixir
def handle_event("next_page", %{value: %{repeat: true}}, assigns), do: ...
def handle_event("next_page", _event, assigns), do: ...
```

With `repeat: false` it runs once per press however long the key is held; the
repeats still belong to the command (a focused control doesn't get them).

The default depends on the key. Space, Enter and Escape activate or dismiss, as
a focused button's Space or Enter activates once per press, so their commands
run once per press: holding Space must not scan 47 pages, nor holding Escape
close one panel after another. Every other key repeats: arrows, Page Up/Down,
Delete/Backspace and letter shortcuts such as `primary-z` are navigation and
editing that people hold down to repeat, as in a text editor or a list.

Menu items' shortcuts (`set_menus`) are not window commands: they run for every
key down, repeats included, as menu accelerators do.

Test it without a keyboard: `press(ui, :space, repeat: 5)` in a `GPUI.Test`
native test sends a press, five auto-repeated key downs and the release; the
inspector's `press KEY --hold MS` / `--repeat N` (and a flow's
`{"cmd": "press", "args": {"key": "space", "hold": 2000}}`) does the same in a
running app.

## Share command IDs with controls

A button can emit the same ID:

```elixir
<UI.button
  id="refresh"
  label="Refresh"
  phx-click="reload_repository"
/>
```

Both the button click and `primary-r` reach the same handler:

```elixir
@impl GPUI.View
def handle_event("reload_repository", _event, assigns) do
  {:noreply, %{assigns | scan_status: :scanning}}
end
```

Keyboard commands use event type `:command`; buttons use `:click`. The event ID
and view handler are shared. Native command observation runs after normal GPUI
key handling and does not intercept propagation. Editing shortcuts handled by a
focused input therefore retain their native behavior instead of also invoking a
window command.

## Focus commands

Combine a command with a monotonic input focus request:

```elixir
@impl GPUI.View
def handle_event("focus_repository_filter", _event, assigns) do
  {:noreply, %{assigns | filter_focus_request: assigns.filter_focus_request + 1}}
end
```

```elixir
<UI.input
  id="repository-filter"
  label="Repository filter"
  value={assigns.filter}
  focus_request={assigns.filter_focus_request}
  phx-change="filter_changed"
/>
```

The repository workspace, process table, and log stream examples use this
pattern for refresh, pause, clear, and filter-focus commands.

## Deterministic tests

`GPUI.Test.command/3` invokes the same application handler without Rust or a
display server:

```elixir
command(runtime, "reload_repository")
assert %{scan_status: :scanning} = assigns(runtime)
```

Use native E2E tests only for platform shortcut matching and focus-sensitive
interaction. `GPUI.Test`'s native harness (`use GPUI.Test, native: [commands: ...]`)
checks shortcuts against the real key handling, held keys included
(`press(ui, :arrow_right, repeat: 3)`).
