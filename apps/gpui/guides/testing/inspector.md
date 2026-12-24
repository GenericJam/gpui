# Inspecting a running app

`GPUI.Inspector` looks at and drives a running application the way a person would,
which tests can't: where every element and text run is on screen, what is under a
point, screenshots, and real pointer, key and typing input dispatched into the window.
Input goes through the window's own hit testing, drag threshold, drop targets and
focused input, and does not depend on which window has focus, so an agent (or you, from
a terminal) can reproduce "dragging this doesn't work" exactly — and every action says
what it changed.

It is built for agents as Playwright is for web pages: every element reports its
state, targets are selectors, actions wait until they can act, assertions retry, and
the parts the operating system draws (file dialogs, the menu bar) are driveable in the
library, the same on macOS, Windows and Linux.

## The agent loop

1. **Launch** the app with `GPUI_INSPECT=1` (`GPUI_INSPECT=1 mix run --no-halt`, or
   through `mix gpui.server`, which starts and attaches to it for you).
2. **Look**: `aria_snapshot` outlines the window as an accessibility tree, one line per
   element with a role, its name, its `#id` when it has one and its state:

   ```text
   - textbox "Title" #title: Invoice 7
   - checkbox "Send copy" #copy [checked]
   - combobox "Language" #language: rust
   - button "Save" #save [disabled]
   ```

   An `#id` is a target as it is (`click save`, or `click '#save'`: in a shell, quote
   it, or `#` starts a comment), which tells apart elements that read the same, such as
   list items with one name.

   `find` returns the matching elements with bounds and state (`visible`, `enabled`,
   `checked`, `selected`, `expanded`, `value`, `focused`, `editable`), the one whose id
   is exactly the text first. A selector with `nth` gives only the match an action
   would take (counting a virtual list's items out of view too), once it is drawn (`[]`
   until then, or when there is none).
3. **Act** on a target taken from what you saw, preferably a selector:
   `fill '{"role": "textbox", "name": "Title"}' "Invoice 8"`, `check "Send copy"`,
   `click language --option Zig`, `click '{"role": "button", "name": "Save"}'`,
   `press enter`, `menu File Save`. Each action waits until its target is there,
   visible (scrolled into view), stable, enabled and would itself receive the input,
   then reports the events the app handled and an `effect`. When it can't, the error
   says which check failed and what covers the target.
4. **Expect** the outcome instead of sleeping: `expect status text Saved --exact`,
   `expect '{"role": "button", "name": "Save"}' disabled`,
   `expect '{"role": "listitem", "within": "inbox", "nth": 3}' selected` (also
   `expanded`; an element that doesn't say so reads `false`),
   `expect assigns document.title '"Invoice 8"'`. It retries until the condition holds
   or the timeout passes, and fails with what it last observed. `text` (and `wait_for`
   a string) matches a case-insensitive part of the text unless `exact`: `Saved` passes
   on "changes saved as a new version". Such a pass carries a `note` saying so; use
   `--exact` (`"exact": true`) for the whole text, or a `/regex/`. An assigns value
   compares as JSON carries it: a `MapSet` equals a list of its elements in any order
   (`expect assigns selected '[]'` for an empty one, `'[["a", 1], ["b", 2]]'` for a set
   of tuples), a tuple the list of its elements, an atom its name, a `DateTime` (or
   `Date`, `Time`, `NaiveDateTime`) its ISO 8601 text. The `assigns` command,
   `expect`'s `observed` and traces write sets and tuples as lists and dates and times
   as ISO 8601 too.
5. **Screenshot** when a picture says more: `screenshot /tmp/after.png --target summary`.

Over the endpoint (`mix gpui.server` turns each command into an MCP tool) the same
commands take JSON arguments; `specs` describes them all with JSON-Schema.

### Targets

A target is an element `id`, `#id` (as `aria_snapshot` and errors write an id), an
accessibility label, a text run's exact text, `X,Y` window points, or a selector object.
`#id` names the element with exactly that id unless an element's id, label or text is
the whole string itself (text such as `#1` keeps matching that text); with a shell's
quotes left on it (`'#save'` or `"#save"`, as Windows' `cmd.exe` passes `'#save'`), it
is that id as well. Selector keys:

| key        | matches                                                            |
|------------|--------------------------------------------------------------------|
| `role`     | `button`, `textbox`, `checkbox`, `switch`, `combobox`, `slider`, … (a clickable element without a role is a `button`) |
| `name`     | the accessible name: label, else the text inside                   |
| `text`     | a text run's text, or a control's label                             |
| `label`    | the accessibility label                                            |
| `test_id`  | the element's `id`, exactly                                        |
| `tag`      | `div`, `text`, `input`, `ui_button`, …                             |
| `has_text` | text anywhere inside                                               |
| `within`   | another target the element must be inside                          |
| `nth`      | which match in document order (0 first, -1 last)                   |
| `exact`    | match text whole and case-sensitively, not as a substring          |
| `position` | `[x, y]` from the element's top-left where the action lands (its center otherwise) |

Text written `/pattern/flags` is a regular expression. A selector must match one
element unless it sets `nth`; otherwise the error lists the matches. A target that
matches nothing names the closest candidates.

### File dialogs and menus

With `GPUI_INSPECT=1`, queue the answer before the action that opens a file dialog
(`file_chooser /tmp/report.pdf`, or `--cancel`): `prompt_path` then takes it and no
system dialog opens. With nothing queued the system dialog opens as usual, and only a
person can answer it. `file_chooser` alone lists the queued answers. An answer no dialog
used stays queued for the next dialog; `file_chooser --clear` drops them all. `menus`
lists the application menus and `menu File Save` chooses an item as the menu bar would.

A text field's context menu (Cut, Copy, Paste, Select All, from a right-click) is drawn
in the window while the inspector is on (`GPUI_INSPECT=1`, `mix gpui.server`, or once
any inspector command has run) and in headless apps, on every platform: the operating
system's menu would hold the app in its own loop until a person closed it. The drawn
menu is in `find` and `aria_snapshot` as a `menu` with `menuitem`s (`menuitemcheckbox`
when checked; a disabled item is not enabled), as are dropdown menus' open panels:

```sh
mix gpui.inspect click note --button right
mix gpui.inspect click '{"role": "menuitem", "name": "Select All"}'
mix gpui.inspect press escape             # closes an open menu
```

The app never opens a system alert (macOS's alert sheet, a Windows message box), so none
can hold up a visible app the inspector drives: confirmations are `GPUI.UI.Overlay.dialog`s
drawn in the window (see [Dialogs](#dialogs)). The only system dialogs are the file
dialogs above; queue their answers.

### What the app opened

`opened` lists what the app handed to the system, oldest first (the last 100), while
`GPUI_INSPECT=1`: URLs it opened with `GPUI.Display.Native.open_url/2` (`kind: "url"`),
files and folders opened with their default application by `open_path/2` (`"path"`) and
paths shown in the file manager by `reveal_path/2` (`"reveal"`), each with its
`target`. `opened --clear` lists them and forgets them, so the next `opened` shows only
what came after. A
headless app opens none of them on the screen (see below), so this is how to check
that a link or an "Open in…" button would have worked.

### Dependency stubs

To fake an app's outside dependencies (device links, HTTP APIs, ports) in a flow without
ad-hoc `eval`, register fakes with `GPUI.Stub` and drive them with `stub`, `stubs`, and
`expect stub` (or boot with `GPUI_STUBS='{"name": ...}'`). Every action's `effect`
reports `stub_calls`, and `Flow.run` resets all stubs before and after each flow. See
[Stubbing outside dependencies](stubs.html).

### File drops

`drop_files TARGET PATH...` drags files into the window from outside the app, as
dragging them from Finder, Explorer or a file manager does, without any of those:

```sh
mix gpui.inspect drop_files attachments ~/Documents/report.pdf ./photo.png
mix gpui.inspect drop_files attachments notes.txt --cancel   # enters, leaves, no drop
```

The window gets the sequence the operating system delivers (gpui's `FileDropEvent`s):
the files enter at the window's edge nearest the target, move to it (`--steps`, 12 by
default, a frame apart) and are dropped there. `UI.drop_target` and any gpui handler
for external paths see a real drag: `phx-drag-enter` with the paths, `phx-drag-move`,
the drag-over state drawn while the files are over the target, then `phx-drop` with the
paths, or with `--cancel` `phx-drag-leave` and no drop. Aim at a part of the target
with a selector's `position`. The paths must exist (a drag from the system only carries
existing files); `mix gpui.inspect` expands relative ones against your directory, the
endpoint against the app's.

The result's `outcome` says what happened: `dropped on attachments`; `no drop: released
over sidebar, which is no drop target for files`; `no drop: drop target attachments has
no phx-drop handler`; `rejected: drop target attachments took no drop` (over 64 paths,
or paths too long); or `cancelled: ...`. In layouts and `at`, a drop target for files
has the feature `file_drop`. The same on macOS, Linux X11 and Wayland and Windows,
headless too.

### Input methods and dead keys

`compose` drives text composition as an input method (IME) does while a person types
Japanese, Chinese or Korean, or an accent with a dead key: marked text (being composed,
drawn underlined), its commit and cancelling it. The edits go through the focused
input's input handler, the one the operating system's input method edits
(`replace_and_mark_text_in_range`, `replace_text_in_range`), the same on macOS, Windows,
Linux X11 and Wayland and headless; no input method of the system is involved or needs
installing.

```sh
mix gpui.inspect compose title にほん                # marked: the field shows にほん
mix gpui.inspect compose title にほん --selection 0,2  # the part being converted
mix gpui.inspect compose title 日本 --commit          # the candidate replaces it
mix gpui.inspect compose title --commit               # or the marked text stays as it is
mix gpui.inspect compose title か                     # marked again, then
mix gpui.inspect compose title --cancel               # removed: Escape in the IME
mix gpui.inspect compose title "´e" --dead-keys       # ´ marked until e: é
```

Text alone marks it, in place of the text marked so far (or of the selection when
nothing is marked); composing again updates it. `--selection START,END` (graphemes of
the text) selects part of it, as an input method shows the clause it converts. With
`--dead-keys` the text's characters are keys and each accent among them (`´` `` ` ``
`^` `¨` `~` `˚` `¸` `ˇ` `¯` `˘` `˙` `˝` `˛`) a dead key: it shows marked until the next
key, which commits the character they compose; a space commits the accent alone, a key
it doesn't compose with commits both (`´q`), and other keys are typed. An accent last
stays marked, for a later `compose` to commit or cancel.

While text is marked the input shows it and its `value` (in `find`, `expect value` and
the result) includes it, but the view isn't told: `phx-change` (a `text_surface`'s
`phx-transaction`) comes when the composition ends, with the text it left, and a
cancelled one sends none, as LiveView does in a browser. A view that renders meanwhile
with the value it last had keeps the composition; one that sets another value replaces
it. `compose` waits until the target is visible and enabled and focuses it; with
nothing focused that takes text it fails with `no_text_input`, and a commit of the
marked text or a cancel with nothing marked fails with `nothing_composed`.

### Scrolling

A `<scroll>` in `find` and layouts has `scroll`: its `offset` (how far its content is
scrolled) and `max` (how far it can be), `[x, y]` in window points, and while its
scrollbar is drawn the scrollbar's `thumb`, `[x, y, width, height]`. Drive it as a
person does, the same on every platform and headless:

```sh
mix gpui.inspect scroll list 120          # the wheel: 120 points down
mix gpui.inspect scroll_to row-42         # scrolls until row-42 is in view
mix gpui.inspect drag 395,112 395,300     # drags the thumb (from `scroll.thumb`)
```

`scroll` checks where the wheel took the scrollable area under the pointer: its result's
`scrolled` has the area's `target`, `offset`, `max` and how far it `moved` (`[0, 0]` at
the end it was turned towards), and the action fails when the area could scroll that way
but didn't follow the delta. `scroll_to` returns the `scrolled` area's offset too. The
view hears where it is through `phx-scroll` (see
[Layout, styling and presentation](layout-styling-and-presentation.html#scrolling)), so
`expect` on the assigns it keeps from it.

### Virtualised lists

`UI.virtual_collection`, `UI.virtual_list`, `UI.tree` and `UI.data_table` draw only the
items in view (and a few around them). The items they draw are in layouts, `find`,
`aria_snapshot` and `a11y_audit` like any element, each with its id and everything
inside it: the collection reads as a `list` (`listbox`, `tree`, `grid`) and its items as
`listitem` (`option`, `treeitem`, `row`), named by their text. The collection is
scrollable: `scroll` over it reports `scrolled`, and its `scroll` has the `offset` and
`max` it scrolls by (a virtual collection's count only the items it has measured, so
they grow as it shows more).

An item the list doesn't draw isn't in the layout: `find` doesn't return it, as nothing
is drawn for it. Actions and `scroll_to` still reach it: when the target is in an item
the window's tree has but the list doesn't draw, the list scrolls that item to its top
(a scroll to the item, as the list's own `reveal` does), then the action goes on as for
any element in view:

```sh
mix gpui.inspect scroll_to '#message-480'     # the list scrolls until it draws it
mix gpui.inspect click '{"role": "option", "name": "Row 150"}'
```

A list fed a window of its items at a time (`total_count` and `offset` with `phx-range`)
has only those in the tree: scroll it with `scroll` until the app loads the one you
want.

`UI.sidebar` draws its groups the same way, in a list below its header: the sidebar
(`ui_sidebar`, its bounds the list's) is scrollable like the lists above, its groups and
menus are in the layout while drawn, and an action or `scroll_to` on an item in a group
it doesn't draw scrolls that group to its top first (`mix gpui.inspect click
'#story-tree'` in the component gallery's default window).

### Pan and zoom

A pan/zoom viewport (`GPUI.UI.pan_zoom/1`, a scanned page or an image) is driven
through the inspector as a person drives it with a trackpad, the same on every
platform and headless:

```sh
mix gpui.inspect scroll page 120          # pans: the content moves up by 120 points
mix gpui.inspect scroll page -100 --modifiers primary   # Ctrl/Cmd + wheel: zooms in
mix gpui.inspect pinch page 2             # a trackpad pinch: twice as large
mix gpui.inspect pinch 200,150 0.5        # zooms out around that window point
mix gpui.inspect pinch page 3 --cancel    # a pinch cancelled: the view goes back
mix gpui.inspect dblclick page            # fitted view <-> actual size
mix gpui.inspect drag page 80,80          # drags the content along
```

Zooming keeps the point under the pointer where it is: aim at a point of the content
(`X,Y` on the command line, `[x, y]` on the endpoint, or a selector's `position`) to
zoom around it. A recorded pinch that turned back at a zoom limit replays as a `pinch`
whose `factor` lists each turn's magnification. In `find` and layouts the
viewport has the feature `pan_zoom`, its zoom as its `value` (`"150%"`, which `expect
value` checks) and its view as `pan_zoom`: `pan_x`, `pan_y` and `scale` as the app
gets them in `phx-change`, and `zoom` (1.0 is actual size). `pinch` returns that view
as it is after the pinch.

### Gestures

Trackpad and touch-screen gestures reach the app as the platforms deliver them, through
GPUI, the same on every platform and headless:

```sh
mix gpui.inspect swipe list up            # two fingers up a trackpad: the list scrolls down
mix gpui.inspect swipe carousel left --distance 300   # pages a sideways area to the right
mix gpui.inspect long_press pad --duration 800        # press, hold 800 ms, release
mix gpui.inspect touch save               # a finger tap: GPUI makes it a click
mix gpui.inspect touch list --by 0,-200   # a finger dragged up 200 points: a pan
```

- **`swipe`** is a two-finger scroll gesture: it starts, moves in `--steps` steps a frame
  apart and ends, and the content follows the fingers (natural scrolling), so a `<scroll>`
  or pan/zoom viewport follows it as it follows a wheel. Its result carries `scrolled`
  as `scroll`'s does.
- **`long_press`** presses, holds and releases: a `phx-pointer` container hears `:down`
  and, the hold later, `:up`, and a click lands on the release. `--touch` holds a finger
  instead.
- **`touch`** puts a finger on a touch screen. GPUI recognizes a touch that stays put as
  a tap (a click on the target) and one that moves as a pan (a scroll of what is under
  where it started, the content following the finger); the finger lifts once it stopped,
  so the pan doesn't fling. `--hold MS` keeps it down first.

What GPUI can't deliver, so neither can the inspector: **rotate** (no platform crate turns
a trackpad rotation into an event, and `PlatformInput` has none), a touch **long press**
(GPUI's touch recognizer makes taps and pans; a held finger is a tap when it lifts),
multi-finger touch gestures (it follows one finger at a time), and the back/forward
**navigation swipe** as such: macOS reports one (three fingers, or one on a Magic Mouse) as
a press of a navigation mouse button, which templates have no handler for. Desktop
platforms report no touches; `touch` dispatches them into GPUI as a touch screen would.

The recorder (`record_start`) writes a press held still for half a second or more as a
`long_press` with its `duration`, and touches as `touch` steps (`by` for a pan, `hold` for
a long one) on a platform that reports them. A trackpad swipe records as the `scroll` it
is.

### Window states

Minimizing, maximizing, fullscreen and moving go through the platform window, as its
buttons, title bar and the window manager do; each waits until the window system reports
the change and the window stopped moving, then returns the window's state:

```sh
mix gpui.inspect minimize                 # {minimized: true, ...}; it draws nothing now
mix gpui.inspect restore                  # as clicking it in the Dock or taskbar
mix gpui.inspect maximize                 # macOS: zoom; it fills the display's visible area
mix gpui.inspect unmaximize
mix gpui.inspect fullscreen               # macOS: a Space of its own, about a second
mix gpui.inspect fullscreen --exit
mix gpui.inspect displays                 # [{id, bounds, visible, primary}], primary first
mix gpui.inspect move_window 200 120      # its top-left corner to screen points
mix gpui.inspect move_window --display 2  # centred on another display
mix gpui.inspect display_scale 2          # as on a 200 % (192 DPI) display
mix gpui.inspect display_scale system     # the displays' own scale again
```

`windows` reports each window's `minimized`, `maximized`, `fullscreen` and `display` (an
id of `displays`) beside its `screen` bounds and `scale`. A view exporting
`handle_window_event/3` hears `:state` with `%{minimized:, maximized:, fullscreen:,
display:, scale:}` whenever these change, from the inspector or from a person. A
minimized window draws nothing, so reading its layout fails saying so until `restore`.

- **`move_window`** takes the window's top-left corner (its frame's, where the platform
  reports one) in the screen points `windows` and `displays` use; with `--display` the
  point is from that display's top-left corner, and without one the window is centred in
  the display's visible area. A window moved onto a display of another scale takes it.
- **`display_scale`** simulates the displays' scale factor (DPI / 96) without touching the
  operating system: every window hears the change as from the platform (macOS: its
  backing scale changes; Windows: the system's `WM_DPICHANGED`; Linux: gpui_linux's
  windows take it), keeps its size in points, and lays out, rasterises and draws at it, so
  screenshots come out at that density; views hear `:state` with the new `scale`, and
  `windows` reports it with `dpi` 96 × it. It is the application's, for every window.

Headless windows simulate the states: a minimized one goes inactive and stops drawing, a
maximized or fullscreen one takes its display's visible or whole size and goes back to
its earlier size, and it moves and takes a simulated scale as a visible one does.
Platform limits: Wayland doesn't tell an app its window is minimized (`minimized` is
`null`), has no request to restore one (the inspector asks to activate it, which some
compositors honour) and doesn't let an app move its windows; a simulated scale applies
there only where the compositor supports fractional scaling. X11 needs a window manager
to minimize, maximize or make a window fullscreen (Xvfb alone has none); moving and the
scale simulation work without one.

### State styles

Elements with state styles (`hover:`, `active:`, `focus-visible:`, `group-hover:`…;
see "State styles" in the layout guide) list them in `states`, and they, keyboard
controls and groups list the states that hold now in `interaction`. Drive and check
them as a person would trigger them:

```sh
mix gpui.inspect hover row
mix gpui.inspect expect remove interaction group-hover/row   # the row's action shows
mix gpui.inspect down save                                    # pressed until `up save`
mix gpui.inspect expect save interaction active
mix gpui.inspect press tab                                    # keyboard focus: focus-visible
mix gpui.inspect expect next interaction '["focus", "focus-visible"]'
```

An element a state hides (`invisible`, until `group-hover:visible`) is not `visible`
in layouts, so actions wait for it to show. A `screenshot` shows what each state
paints.

## Turning it on (development mode)

Two switches, both meant for development only:

1. **A development build of the native library.** Any `MIX_ENV` except `prod` and
   `release` builds it with window capture (gpui's test-support features), into its own
   `priv/native/gpui_nif_*-inspect` library next to the production one (a precompiled
   install downloads the `-inspect` release archive). That is what `mix run`,
   `iex -S mix` and `mix test` give you; nothing to configure. A production build
   (`MIX_ENV=prod`, a release) leaves capture out: everything below still works there
   except `screenshot` and the live view.
2. **Inspection at run time:** `GPUI_INSPECT=1`, or for every development run
   `config :gpui, inspect: true` in `config/dev.exs`. Never turn it on in production:
   the endpoint runs `eval`.

```sh
GPUI_INSPECT=1 mix run --no-halt          # then: mix gpui.inspect aria_snapshot
```

`mix gpui.server` (the `gpui_dev` package) sets `GPUI_INSPECT=1` itself for the apps it
launches. `mix gpui.dev` is unrelated: it runs the bundled examples with source reload.

Each runtime then records its windows' layout every frame and opens a local endpoint
(127.0.0.1, a random port and token, written owner-only to
`<user cache>/gpui/inspect/<os pid>-<n>.json` and removed when the app stops). Without
the variable nothing is recorded or opened. `GPUI_INSPECT_FILE=<path>` writes the endpoint file there instead,
for a test harness that started the app and needs to find it. Inside the app's node, `GPUI.Inspector`
works either way: the first layout request turns recording on.

## Headless

To drive an app without its windows ever appearing on your screen, add `GPUI_HEADLESS=1`
(or `config :gpui, headless: true`):

```sh
GPUI_HEADLESS=1 GPUI_INSPECT=1 mix run --no-halt   # then: mix gpui.inspect aria_snapshot
```

The windows are real platform windows, laid out and rendered by the same renderer, that
are never shown: never ordered onscreen (macOS), mapped (X11), given a buffer (Wayland)
or shown (Windows). The app never activates or takes focus; on macOS it has no Dock
icon. The system's mouse and keyboard never reach it, so an agent can work in the
background while you use the machine. Everything in this guide works as with visible
windows: layout, `find` and `aria_snapshot`, every action (including focus and typing),
drags, scrolls, dialogs, `menu`, `file_chooser`, `resize`, `close`, and in development
builds `screenshot` and the dashboard's live view. `capabilities` reports
`"headless": true`.

What differs:

- `activate` (and `GPUI.Display.Native.activate_window`) makes the window the app's
  active window, so it is `focused` and its focus events fire, without bringing
  anything forward. A newly opened window becomes active the same way, as a shown one
  would.
- A system file dialog is never shown: queue the answer with `file_chooser` first;
  one that finds nothing queued reads as cancelled. Window prompts render inside the
  window.
- The app's own minimize, zoom, fullscreen and attention requests do nothing; the
  inspector's `minimize`, `maximize` and `fullscreen` simulate those states (see
  "Window states"). The cursor and the system bell are left alone. The clipboard is the
  process's own, not the system's.
- Nothing is handed to the system to open: a URL, a file opened with its default
  application or a path revealed in the file manager opens no browser, app or file
  manager window. `opened` lists them instead. System notifications aren't posted,
  and the Dock menu, recent documents and URL scheme registrations are left alone.

The switch is read once, when the native application starts; every window in that OS
process is headless. Platform status: macOS, Linux X11 and Wayland are covered by the
headless end-to-end test; Windows is implemented the same way (hidden windows, resized
without activation) and covered by CI's Windows job. `ZED_HEADLESS=1` is unrelated: a
build switch for real GPUI without a desktop, with no windows at all.

Headless windows still need a display to render on. On Linux with neither `DISPLAY` nor
`WAYLAND_DISPLAY` set, GPUI runs its own headless platform instead: windows lay out and
take every action, but draw nothing, so `capabilities` reports `"screenshot": false`,
`windows` gives their `platform` as `"headless"`, and `screenshot` (and screenshot
assertions) fail saying there is no display. Run the app under a display server there,
e.g. `xvfb-run -a mix run --no-halt`.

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

Output is JSON, floats written out (`2000.0`, not `2.0e3`), except `aria_snapshot`,
which prints its outline as text (`--json` for `{"snapshot": ...}`). The shapes differ by
command, as the endpoint replies: `find` is an array of elements, `wait_for`
`{"query", "found": [...]}` (or `"gone": true`), `assigns` the assigns map itself.
`mix help gpui.inspect` lists every command.

Before Mix can find a dependency's task it compiles the dependencies that changed. With
GPUI a path dependency that you (or another agent) are editing, the next
`mix gpui.inspect` in the app first rebuilds GPUI, its native library included: minutes
before the command runs, the compiler's output on stdout ahead of the JSON (piped into a
command that stops reading early, such as `head`, the build itself fails), and a
rebuilt native library under the running app crashes it. The command only talks to the
running app, so give the app's `mix.exs` this alias and it runs the GPUI the app was
last built with, compiling nothing:

```elixir
def project do
  [
    # ...
    aliases: ["gpui.inspect": &gpui_inspect/1]
  ]
end

# mix gpui.inspect only talks to the running app: run the GPUI it was built with,
# without compiling changed dependencies first (they are built if they never were).
defp gpui_inspect(args) do
  Mix.Task.run("deps.loadpaths", ["--no-deps-check"])
  if !Code.ensure_loaded?(Mix.Tasks.Gpui.Inspect), do: Mix.Task.rerun("deps.loadpaths")
  Mix.Task.run("gpui.inspect", args)
end
```

The app was built when it started (and by `reload`), so that is the client that matches
it. In a project where GPUI was never built (a fresh checkout) the alias builds the
dependencies first, as Mix would without it. For one command without the alias,
`mix do deps.loadpaths --no-deps-check + gpui.inspect layout` skips the compile, but
only once GPUI has been built: before that it says the task could not be found.

With several apps running, `--app NAME`, `--pid OS_PID` or `--file ENDPOINT_FILE` picks
one; the most recently started one is driven otherwise. An app that allows one instance
hands off to the copy already running and exits, so the copy you started may not be the
one answering: when the `--pid` (or the app that wrote the `--file`) has exited,
`mix gpui.inspect` fails saying so and names the running copies (`process 123 has exited;
endpoint …/456-1.json belongs to pid 456 (MyApp), which is running`) instead of driving
one, and when an app that exited left a newer endpoint than the one it drives, a note on
stderr says so. Naming the app that exited needs the endpoint file it left: the first
command that finds it dead (any `mix gpui.inspect`, `list` included) deletes it, so later
ones only say that no app matches; a `--pid` that exited is still reported as exited,
with every running copy listed. An app `mix gpui.server` launched that exits cleanly
before it opens its endpoint while another copy runs in the same directory reports that
copy in the same words (`launch`'s error, the app's `handoff`); a crash or a non-zero
exit is reported as one.

### What an action did

Every action (`click`, `fill`, `check`, `drag`, `press`, `type`, `menu`, ...) waits for
the app to settle, then reports the events it handled and an `effect`:

```json
{"handled": 1, "assigns_changed": ["screen"], "redrawn": true, "verdict": "changed state"}
```

`no effect: nothing handled` means the input reached nothing that answers it — the usual
sign of a wrong target, a disabled control or a missing handler.

A click on a select or combobox only opens its list, so its verdict says so and how to
choose. Pass the option (its label or value) to open it and choose in one step, which
reports the change as `select_option` does:

```sh
mix gpui.inspect click scan-with --option Webcam
```

Over the endpoint that is `{"target": "scan-with", "option": "Webcam"}`; from Elixir,
`GPUI.Inspector.click(runtime, "scan-with", option: "Webcam")`; in a flow,
`{"cmd": "click", "args": {"target": "scan-with", "option": "Webcam"}}`.

Choosing succeeds once the application has handled the change. An option that starts an
action rather than picking a value ("Set up a device…") leaves the select showing the
app's value: `value` is that value and the verdict adds `the application kept "phone"`.
A disabled option (`disabled: true`) can't be chosen and fails with its name. While a
select is open its options are in the layout as `option`s inside it (`selected` for the
app's value, `enabled: false` when disabled), so `click '{"role": "option", "name":
"Set up a device…"}'` after opening it works as well.

A drag also reports an `outcome`, which is usually the diagnosis:

- `dropped on row-5 (after)`;
- `ended without a drop: last over row-5 (after), released over list, which is no drop target`
  (the release landed in a gap between targets);
- `no drag started: nothing under the press is a drag source (top: row-3)`.

A drag to a target out of view in the scrollable area that also holds the source (two
rows of one long list) can't scroll the target into view first: that would scroll the
source away. So it presses on the source and, with the button held, turns the wheel
over the list until the target shows, as a person does (a virtual list first scrolls to
an item it doesn't draw yet), then moves there and releases; its `scrolled` gives the
list's new `offset` and how far it `moved`. A source that moves anyway while the target
is brought into view is pressed where it is now, or the drag fails saying so (`no drag:
div #grip-1 scrolled out of view in div #pane when "row-9" was brought into view`). To
do it step by step, `down` on the source, `move` with
`button: "left"`, `scroll` the list and `up` on the target: the press holds through the
wheel turns.

`at` answers per interaction (`click`, `drag_source`, `drop_target`, `file_drop`,
`pointer`, `focus`, `scroll`) which element a press, drag or drop at that point reaches.

### Typing

`type TEXT` types into the focused input, one character at a time with the app handling
each, as a person types; `--into TARGET` clicks the target first. `fill TARGET TEXT`
replaces an input's text and checks it shows it afterwards. `press` sends one keystroke
(`enter`, `backspace`, `ctrl-a`, `cmd-s`, `primary-s`) through the window's key
bindings, to `--target` when given. `press KEY --hold MS` holds it down for `MS` ms and
`press KEY --repeat N` for `N` repeats, with the OS's auto-repeat (the first repeat after
500 ms, then one every 33 ms, as `xset r rate 500 30`): the window sees the key go down,
its auto-repeated key downs and its release through the same input path as a real held
key, so "holding Space scans once" is a flow step
(`{"cmd": "press", "args": {"key": "space", "hold": 2000}}`), with no xdotool or visible
display. The result gives the `repeats` sent and `held_ms`. One press holds a key for at
most 60 s. A hold can span presses with other steps between them, as a click while
holding a key does: `--no-release` (`"release": false`) leaves the key down (the press
ends at its last repeat), and the next `press KEY --held` (`"held": true`) goes on
holding it without a new key down, its repeats every 33 ms from its start, then releases
it (unless it too has `--no-release`); `--held` alone only releases it.

### Waiting

Actions wait on their own: a target has to be there, visible, unmoved across two drawn
frames (so a dialog or panel that is still animating in is waited for), enabled and the
element that would receive the input. Don't sleep before an action; `expect` after it.

`settle` returns once the app has no queued work and has drawn its last change.
`wait_for QUERY` polls the layout until something matching appears (`--gone`:
disappears), failing after `--timeout` milliseconds (default 5000). A string QUERY
matches as `find` does, by a case-insensitive part of an id, label, name or text: when
none of the matches is exactly it, the reply's `note` says so. Wait for a whole text
with a selector: `wait_for '{"text": "Saved", "exact": true}'`.

Reads (`find`, `layout`, `tree`, `aria_snapshot`, `at`, `expect`) look at the frame that
drew the window's latest tree: a change the runtime has synchronized when they start
(an `eval` of `GPUI.Runtime.send_view/3`, an event an action caused) is drawn first and
is in what they see, without a `settle` or `wait_for`. `GPUI.Stream.await_presented/3`
returns once a window has finished drawing the stream frame, so a read after it sees the
layout that frame gave its image. A change the app makes later on its own (a message it
sends itself, a timer, a task's result) needs `wait_for` or `expect`.

An element's bounds always come from the frame that drew the tree its id, role and state
come from, never from a frame of another tree (which would give elements their
neighbours' ids, as when pictures or icons arrive just after start). The native display
says which tree each frame drew, so a read is that frame with that tree, also while the
app keeps changing its view; it may then be a frame behind the newest change, which the
next read or `expect` sees. With a display that can't say, a read during which the
window's tree changed is made again. A read fails, saying why, once its `--timeout`
(5000 ms for reads without one) passes without such a frame: when the window doesn't
draw (minimized, or hidden: on macOS a hidden app's windows), or, with a display that
can't say which tree it drew, when the app changed the window's tree during every read
until then. A window covered by others (the terminal or editor driving the app, or on
another macOS Space) is read and acted on as any other: while a read waits for its frame
it draws, although the system draws nothing for it (macOS stops a covered window's
frames, and so does X11 for a window without the Composite extension). The recorder
(`record_start`, `mix gpui.record`) resolves clicks the same way; a window it can't read
as drawn keeps the last one it could for resolving input, and reports no field values
from it.

### Dialogs

The content of an open `GPUI.UI.Overlay.dialog` is part of the window's layout and its
accessibility outline, inside a `dialog` node marked `modal` and named by its title:

    - dialog "Rename" #rename [modal]:
      - textbox "Name" #rename-name: Draft
      - button "Save" #rename-save
      - button "Close" #rename-close

The dialog's id is a target (`aria_snapshot --within rename`); its buttons are targets
like any other, and its close button (×) is `#<dialog id>-close`. While it is open, the
page behind it doesn't take input: an action aimed there fails, naming the dialog. The
dialog has focus when it opens and is a Tab stop of its own (so Tab stays in a dialog with
no control); `focus rename` focuses it while it is open, and `press tab` says where focus
went (`focused`).

### The application itself

- `logs [--since MARK] [--level warning]`: recent `Logger` messages; `mark` returns a
  mark to read from, so `mark`, act, `logs --since` shows what one action logged.
- `health`: whether the runtime, session and display are alive, their queues and memory,
  logged errors and warnings, and whether the display is in step with the runtime. Its
  `native` is the native library the app loaded: `variant` (`GPUI.Native.NIF`'s build,
  e.g. `gpui-component-inspect`), cargo `features`, `profile`, the `source` checkout it
  was built in and that checkout's `commit` then (`git describe`, with `-dirty` for
  uncommitted changes; `nil` when unknown), the `path` the operating system loaded it
  from and `built_at` (that file's time when it loaded: a rebuild while the app runs
  doesn't change it). With a main checkout and a worktree both built and running, it says
  which one an app runs. `precompiled` is `nil` for a source build; for a downloaded
  precompiled release it names the release `version`, the Rust `target`, the `variant`,
  the `artifact` (archive) and its `checksum`, and `commit` is the release's commit.
- `windows`: each window's id, title, size, platform, screen bounds, scale and focus, and
  what the operating system knows it by: `handle` (the `HWND`, X11 window, Wayland
  surface or `NSView`, in hex), the process's `pid`, `dpi` (Windows: the window's;
  elsewhere 96 × scale), `icon` (`set`: whether it shows the application icon, the Dock
  on macOS; `sizes`: the pixel sizes of the images showing one, on Windows the big and
  small icon at its DPI) and `app_id`: on Windows the process's AppUserModelID as Windows
  reports it (taskbar grouping and pinning), on Linux the X11 `WM_CLASS` / Wayland
  `app_id` from the identity, on macOS the bundle identifier (`nil` under `mix run`).
- `attest`: whether every loaded module matches its compiled file (stale code shows up
  in `stale`).
- `reload`: recompiles edited code into the running app and redraws, reporting compiler
  diagnostics and the modules it reloaded. It covers the app's project and its path
  dependencies (GPUI itself when the app uses a checkout). Native code can't be swapped
  into a running app: when a NIF's Rust sources or library changed, `reload` compiles
  nothing and answers `restart_required: true` with the changed files; restart the app.
- `eval CODE`: evaluates Elixir in the app with `runtime` bound — also the way to put
  test data in place (call the app's own functions) before driving the UI over it. It
  runs as long as the code does; with `--timeout MS` code still running then is stopped
  and the command fails saying so.
- `dialogs`: open dialogs with their titles and buttons.
- `capabilities`: the commands, the platform, and whether screenshots, input, the
  animation clock and frame timing (`frame_times`) work.

### Screenshots

`screenshot PATH` writes a PNG of the window; `--target TARGET` crops it to one element.
The app renders its last frame again offscreen for it (gpui's own renderer, no capture
tool), so it works the same on macOS, Windows, X11 and Wayland, and whether or not the
window is covered by other windows. Over the endpoint, a `screenshot` without `path`
returns the PNG base64-encoded; from Elixir, `GPUI.Inspector.screenshot(runtime, nil,
target: "save")` returns its bytes.

Capture relies on gpui's test-support features, which make gpui draw eagerly, so only
development builds of the native library include it (any `MIX_ENV` except `prod` and
`release`). In a production build, `screenshot` reports that it was left out.

### Real data

Inputs are real: a click on Save saves, a drag moves the user's pages. Point the app at
scratch data (its own environment variables or config for data and export folders)
before letting an agent drive it, and queue `file_chooser` answers inside those folders.

## Clock and animations

Animations make screenshots differ from run to run and frame to frame. `clock` controls
animation time, as Playwright's clock does for a page:

```sh
mix gpui.inspect clock finish        # finite animations at their end, spinners at their start
mix gpui.inspect clock pause         # everything holds its current frame
mix gpui.inspect clock advance 250   # exactly 250 ms more of every animation, then held
mix gpui.inspect clock resume        # time runs again from where it stopped
mix gpui.inspect clock               # {state, now_ms, caret}
```

Over the endpoint: `clock {"pause": true}`, `{"advance": 250}`, `{"finish": true}`,
`{"resume": true}`, `{}` for the state; from Elixir, `GPUI.Inspector.clock(runtime,
:pause)`, `{:advance, 250}`, `:finish`, `:resume`, `:status`. Each returns `%{state:
"running" | "paused" | "finished", now_ms:, caret:}` once the app's windows have drawn a
frame at the new time.

- **Paused** time stands still: nothing moves however long you wait, and an animation
  that starts while paused (a transition after a click, a new spinner) starts at the
  paused time, so after `advance 250` it shows exactly its 250 ms frame on every run.
  Advancing a running clock pauses it first.
- **Finished** time stands still with every finite animation (enter motion, a switch's
  slide, a progress bar's change, a dialog opening) at its end and every repeating one
  (spinners, indeterminate progress, skeletons) at its start: the frame a screenshot
  comparison wants. Pausing after finishing returns to the paused time it had.
- **The caret** of text inputs is hidden while paused or finished; `caret: "initial"`
  (`--caret initial`, `caret: :initial`) draws it steadily instead. While running it
  blinks, unless resumed with `caret: "hide"`.

The clock covers gpui's animation elements and springs (so every `motion_*` transition
and the native spinners), animated images, and gpui-component's transitions, spinners,
progress, skeletons, dialogs, sheets, notifications, scrollbar fade and caret. Timers the
app starts itself, hover and tooltip delays, and input timing run on real time. It is the
native application's clock: one for every window, in any build (not only development
ones). Leave it running when you are done (`clock resume`). A display without a clock
answers `{:error, :unsupported}`.

## Performance

`perf` says how fast the app draws and how much memory it holds, since a mark:

```sh
mix gpui.inspect perf --mark warm        # after warming the app up: take mark "warm"
mix gpui.inspect click load-report       # ... act ...
mix gpui.inspect perf warm               # what happened since
mix gpui.inspect expect perf '{"since": "warm", "max_frame_ms": 50, "memory_growth_mb": 20}'
```

For each window it reports the `frames` drawn since the mark and their build-and-paint
time, timed natively from the window's render to the end of its paint (the work a frame
costs the app, not when the screen shows it): `avg_ms`, `p95_ms`, `max_ms`, and `slow`,
the frames over `slow_ms` (default 16.7, a 60 Hz frame; `--slow-ms` to change). `memory`
has the BEAM's (`beam_mb`) and the whole process's resident memory (`rss_mb`: the BEAM,
GPUI and the graphics driver's buffers; the working set on Windows) and their growth since
the mark. Without a mark, frames count from when each window opened. A window keeps its
last 4096 frame times. It works the same headless and visible, on macOS, Linux and
Windows.

A mark (`--mark NAME`, `{"mark": "warm"}`, `GPUI.Inspector.perf(runtime, mark: "warm")`;
`true` names it `"default"`, the mark `perf` and `expect perf` measure from unless given
`since`) is taken after a full garbage collection, so growth since is memory that
stayed. Mark after a warm-up (caches filled, fonts loaded, the screen visited once),
then act and measure: growth across a few repetitions of the same action is what leaks.

`expect perf` checks once, without retrying: `max_frame_ms`, `p95_frame_ms` and
`avg_frame_ms` (each window's), `slow_frames` (all windows), `min_frames` (so a frame
limit isn't met by drawing nothing), `memory_growth_mb` (resident memory) and
`beam_growth_mb` since the mark; memory limits need the mark. A failure names each limit
exceeded and what was measured. Flows replay `perf` marks, so a smoke flow can warm up,
mark, act and assert. Every step of a trace records the frames drawn and the memory
during it.

## UI scale, text size, appearance and clipboard

An agent checks how the app handles bigger text, dark mode and copy and paste without
touching the computer's settings (and another display's DPI with `display_scale`, see
"Window states"):

```sh
mix gpui.inspect ui_scale                # {ui_scale, system}: the app's scale, following the system's?
mix gpui.inspect ui_scale 1.5            # the app's own scale (as GPUI.Display.Native.set_ui_scale/2)
mix gpui.inspect ui_scale system         # follow the system's text size from now on
mix gpui.inspect text_scale 1.5          # as if the user made system text 1.5 times bigger
mix gpui.inspect text_scale system       # the real setting again
mix gpui.inspect appearance dark         # every window reports dark, as if the system switched
mix gpui.inspect appearance system       # the system's appearance again
mix gpui.inspect clipboard set 'Grace Hopper'   # then press primary-v in an input pastes it
mix gpui.inspect clipboard               # {text}: what the app copied (null when none)
mix gpui.inspect clipboard clear
```

Over the endpoint: `ui_scale {"scale": 1.5}` (or `"system"`), `text_scale {"scale":
1.5}`, `appearance {"mode": "dark"}`, `clipboard {"set": "text"}` / `{"clear": true}`,
and each with `{}` to read; from Elixir, `GPUI.Inspector.ui_scale/2`, `text_scale/2`,
`appearance/2` and `clipboard/2`. A change returns once the app has handled it and every
window is quiet and drawn.

- **`ui_scale`** sets the app's scale (`GPUI.Display.Native`'s `:ui_scale`): every
  template length is multiplied by it, the windows lay out again and each window's root
  view hears `handle_info({:ui_scale, scale}, assigns)`. A window smaller than its
  `min_size` at the new scale grows to it, and goes back to its earlier size and place
  when the scale drops again, unless it was resized or moved since.
- **`text_scale`** simulates the operating system's text size setting. An app started
  with `ui_scale: :system` reacts exactly as to the user changing the setting: it lays
  out at the new scale and its views hear `{:ui_scale, scale}`; an app with a scale of
  its own doesn't, so nothing it draws changes: the result's `system` is `false` and
  its `note` says so (use `ui_scale` on such an app). `text_scale system` reads as a
  change back to the real setting. The simulation is the native application's, so every
  display in the app that follows the system sees it; end it when you are done.
- **`appearance`** makes every window report light or dark: views exporting
  `handle_window_event/3` hear `:appearance` with the new value, as for a change of the
  system's setting, and whatever they derive from it (their theme) follows. The window
  frame the operating system draws keeps the system's look. It is the application's,
  for every window; `appearance system` follows the system again.
- **`clipboard`** is the app's: headless, the process's own (nothing else sees it);
  otherwise the system's, which other apps share. Set it before the app pastes (its
  Cmd/Ctrl+V), read it after the app copies.

The operating system's settings are never changed. `capabilities` says `environment:
true` where the display supports these; others answer `{:error, :unsupported}`.

## Screenshot comparison

`expect` with `screenshot` asserts that the window, or one element, looks like a
baseline image, as Playwright's `toHaveScreenshot` does:

```sh
mix gpui.inspect expect screenshot settings                     # the whole window
mix gpui.inspect expect screenshot login-form --target login-form --mask clock
```

Over the endpoint: `expect {"screenshot": "login-form", "target": "login-form", "mask":
["clock"]}`; from Elixir, `GPUI.Inspector.expect(runtime, "login-form", screenshot:
"login-form", mask: ["clock"])`. `GPUI.Inspector.Screenshot.compare/3` compares two
PNGs directly.

It captures the window until two captures in a row are identical, compares that with the
baseline, and retries until they match or `timeout` passes (default 5000 ms). Before
capturing it finishes animations (`animations: "disabled"`, the default; `"allow"`
captures them running) and hides the text caret (`caret: "hide"`; `"initial"` leaves it),
through `GPUI.Inspector.clock/3`, and puts the clock back afterwards.

- **Comparing.** Two pixels differ when their color distance exceeds `threshold`: the
  YIQ distance pixelmatch uses (brightness weighs more than hue, alpha is blended over
  white), from 0 (any change) to 1, default 0.2. There is no anti-aliasing detection.
  It passes when at most `max_diff_pixels` (default 0) pixels differ, or a
  `max_diff_pixel_ratio` fraction of them; given both, the smaller limit counts. An
  image of another size never matches.
- **Masks.** `mask` is a list of targets; every element each matches is painted magenta
  in both images before comparing. Mask what changes from run to run: times, avatars,
  generated ids.
- **Baselines** are per platform, since fonts and antialiasing differ, and per display
  scale, since a capture is in device pixels:
  `test/screenshots/<name>-<darwin|linux|windows>.png` at scale 1 and
  `<name>-<platform>@2x.png` (`@1.5x`, ...) at others, under the app's working
  directory. A machine whose display has another scale writes and compares its own.
  `GPUI_SCREENSHOTS_DIR` in the app's environment or `dir` changes the directory.
  Commit them with the code.
- **A missing baseline** is written from the capture and the assertion fails saying so,
  as Playwright does: look at the image, then run again.
- **Updating.** `update: true` (`--update`), `GPUI_UPDATE_SCREENSHOTS=1` in the app's
  environment, `run_flow`'s `update_screenshots` or `mix gpui.smoke
  --update-screenshots` rewrite a baseline that doesn't match (or is missing) from the
  capture, and the assertion passes. Review the changed images before committing them.
- **Failures** write `<name>-expected.png` (the baseline), `<name>-actual.png` and
  `<name>-diff.png` (differing pixels red over a faded copy of the baseline) into the
  step's folder of the trace being recorded, `shots/0007/` for step 7, which the trace
  viewer shows side by side, else into the app's `_build/gpui_screenshots/`. The error
  gives the number and share of differing pixels and the paths.

PNGs are read, written and compared in plain Elixir, so comparison needs nothing more
than capture does (a development build of the native library). A 1100×800 capture
decodes in roughly 10 to 100 ms depending on the encoder's row filters.

## Accessibility checks

Three checks turn what a person would try with a keyboard and a screen reader into
results an agent can assert on. Run `a11y_audit` after a UI change; use `tab_order` and
`announcements` when the change is about keyboard or screen reader behaviour.

```sh
mix gpui.inspect a11y_audit                      # findings, errors first
mix gpui.inspect a11y_audit --rules contrast,name --within form
mix gpui.inspect tab_order                       # Tab and Shift+Tab order, and what's wrong
mix gpui.inspect announcements [--since MARK] [--clear]
mix gpui.inspect expect tab_order email,password,sign-in
mix gpui.inspect expect a11y 0                   # no findings (a11y '{"max": 0, ...}')
mix gpui.inspect expect announced "Saved"
```

**Tab order.** `tab_order` presses Tab from nothing focused, through the window's own
key bindings as a person's keyboard would, until focus comes back to the first stop,
then does the same with Shift+Tab, and puts the focus back where it was (`restored`).
Each stop has its `id`, `role`, `name`, `rect` and whether it is `visible`. `problems`
says what a keyboard user would run into: a `trap` (Tab doesn't move focus off an
element, or cycles in a region without coming back), `incomplete` (no way back to the
first stop), a `hidden` stop (no size, outside the window or clipped away), focus `lost`
to nothing, an `unidentified` stop (a control without an id, or a part of one the layout
doesn't record), a `double` stop (Tab stays on one control for two presses) and a
`reverse` order that isn't Tab's reversed. The app sees the key presses, as it would a
person's: its focus and key handlers run. With a modal dialog open, the walk starts inside
it (on its first control with an id, else where focus is) rather than from nothing
focused, since taking focus away would release the dialog's focus trap; the report names
the `modal`, its order begins at that control, and the keyboard rules leave the inert page
behind the dialog out. `expect {"tab_order": ["email", "Password",
"/^Sign/"]}` asserts the order by ids or accessible names.

**Focus and window shortcuts.** A focused button, link or radio takes Space and Enter, so
a window's plain-key shortcut on those keys reaches the window only with nothing focused.
`press escape` (when nothing in the window handles Esc: no showing tooltip, which one Esc
only hides, no control handling it and no window Esc shortcut) and a `click` on a spot where
nothing takes the focus let go of it, as for a person; `blur` does it directly, and the
app can with `GPUI.Runtime.blur/2`. A window declared with `release_focus(false)` keeps
the focus on Esc and such clicks. A shortcut declared `priority: :window` fires even with
a control focused, and the control doesn't activate. A radio group is one Tab stop, at its
checked option; arrow keys move the check and the focus together, so after `press right`
the newly checked radio is `focused` once the app has taken the change. The same goes for
`accessibility_role="radio"` elements with ids inside an `accessibility_role="group"`
(a segmented control): arrows click the next radio. `find` and `aria_snapshot --format
tree` give an element's `description` (`accessibility_description`, or a `title` on an
element named otherwise).

**Audit.** `a11y_audit` returns findings, each with its `rule`, `severity`, the
`element` (`id`, `role`, `name`, `tag`, `rect`), a `message` and a `fix`:

| Rule | Severity | Finds |
| --- | --- | --- |
| `name` | error | a control (clicks, focus, or an interactive role) without an accessible name |
| `label` | error / warning | an input, select or slider without a label; one named only by its placeholder is a warning |
| `alt` | error | an image without a text alternative |
| `role` | error | a click handler without a role: screen readers see a plain group and Tab skips it |
| `state` | error | a checkbox, switch or radio without its checked state, a slider or progress bar without its value, a tab without its selected state |
| `duplicate_id` | error | an id used by more than one element |
| `keyboard` | error | an enabled control that takes focus but Tab never reaches |
| `focus_trap` | error | Tab stuck on an element or in a region |
| `focus_hidden` | error | a Tab stop that isn't visible |
| `focus_order` | warning | focus lost, an unidentified or double stop, Shift+Tab disagreeing |
| `contrast` | error | text below WCAG AA: 4.5:1, or 3:1 for large text (24 points, or 18.66 bold) |

`rules` / `exclude` choose rules, `within` limits the findings to one element. The
keyboard rules walk the Tab order. Contrast takes the text's color, size and weight and
the background colors under it from the styles the native layout records, in any build
(`source: "style"`). Where styles can't tell (text over an image or a gradient, a
component that paints its own background and label, or no background at all), it is
measured in a capture of the window (`source: "pixels"`, development builds): the
commonest color in the text's box is its background, the color contrasting most with it
the text's. What neither can measure is listed under `contrast.unchecked`. A text run's
own background (`<text class="bg-black text-white">`) counts as what it is drawn on.
Disabled controls and the text inside them are exempt, as WCAG exempts inactive
components. Opacity applied to a whole element is not taken into account.

With a modal dialog open, the page behind it is inert and drawn dimmed under the
dialog's overlay, so contrast is measured only in the dialog (and a popup menu open over
it): `contrast.behind_modal` counts the text left out, and `modal` (`id`, `title`) names
the dialog, as `tab_order` does. The other rules still look at the whole window. Audit
the page with the dialog closed.

A radio group is one Tab stop, so `keyboard` counts a radio (`accessibility_role="radio"`
with an id and `phx-click`) as reached when Tab reaches another radio of its nearest
`accessibility_role="group"` ancestor: the arrow keys take it from there, and unchecked
options aren't findings. A radio in no group, or in a group none of whose radios Tab
reaches, still is.

To make a flow fail on new findings, add an `expect` to it:
`{"cmd": "expect", "args": {"a11y": {"max": 0}}}` (or `"severity": "error"` to count only
errors, `"rules"`, `"exclude"`, `"within"`). The failure lists the findings, one a line.

**Announcements.** A live region is an element with `accessibility_live` (`polite` or
`assertive`) or the `status` role. Screen readers announce it when its accessible name
changes (its text, unless it has an `accessibility_label`). While inspection is on, every
change is recorded as it happens, between inspector calls too: `announcements` returns
them with `seq`, `time`, `politeness`, `text`, the `previous` text, `window`, `id` and
`role`, and a `mark` to pass as `since` for only newer ones; `clear` forgets them.
Without `GPUI_INSPECT=1` (from Elixir), recording starts with the first
`GPUI.Inspector.announcements/2` call. As with screen readers, a region that appears with
its text already in it, or changes to empty text, announces nothing: render the region
from the start and change its text, or announce a one-off message with
`GPUI.Runtime.announce/4`, recorded as it is made (no `id`, `role` or `previous`). To
check that an action is announced:

```sh
mix gpui.inspect announcements --clear
mix gpui.inspect click save
mix gpui.inspect expect announced "Saved"
```

These checks read the same accessibility model screen readers are given (roles, names,
states, live regions), not the screen reader itself. Still check with a real screen
reader (VoiceOver, NVDA, Orca) what they can't: how a screen reader phrases and orders
what it reads, its own navigation (rotor, browse mode), announcements it drops or merges,
and platform differences in the native accessibility tree.

### What the operating system exposes

`aria_snapshot` and the checks above read the inspector's model, built from the layout.
`os_a11y` reads what a screen reader actually gets: the window's tree as the operating
system's accessibility API exposes it, from GPUI's AccessKit tree through the platform
adapter. It then compares that tree with `aria_snapshot`. The readers are UI Automation
on Windows, NSAccessibility on macOS, and AT-SPI on Linux. Visible and headless windows
are read alike. It reads the elements screen readers move between (UI Automation's
control view, the NSAccessibility tree, the AT-SPI tree); it doesn't read the text a
TextPattern would give. On Linux it reads AT-SPI over D-Bus from the accessibility bus's
registry down to this process's window (matched by the D-Bus connection's pid, then
window title).

```sh
mix gpui.inspect os_a11y                  # the OS tree as an outline, and the differences
mix gpui.inspect os_a11y --format tree    # the OS nodes: native role, rect, state
```

The OS tree comes in `aria_snapshot`'s shape. Roles use the inspector's names for what
the platform presents: UI Automation's `Edit` is `textbox` and its `Text` is `text`;
AT-SPI's `entry` is `textbox`, `label` and `static` are `text`, and `toggle button` is
`button` with a `checked` state. Each node also carries `native` (UI Automation: control
type, localized control type, ARIA role, class and framework; AT-SPI: `atspi_role` and
`localized_role`) and a `rect` in window points. The window's frame or title bar is left
out.

The comparison preserves `aria_snapshot`'s public value contract: selects still have
their application values there, but `os_a11y` resolves the selected option's label for
comparison with what the OS exposes. Unlisted text in an editable combobox is compared
literally. A wrong selected label still produces a value difference.

Off-screen live regions are included in the comparison's expected tree, even with a
zero-sized rectangle, because screen readers can receive their announcements. Regions
hidden by `visibility: hidden` or not rendered remain excluded; ordinary off-screen
controls remain excluded too. Missing live regions and incorrect live text still
produce differences.

`<scroll>` creates an accessible scroll container with the author's id, when supplied.
The pinned macOS adapter does not expose `ScrollView`, so GPUI uses an accessible group
there. Anonymous grouping containers are flattened on both sides; identified or named
scroll containers must still be present.

Each entry in `differences` has:

- a `kind`:
  - `missing`: the inspector has the node, but the OS doesn't expose it;
  - `extra`: only the OS has it;
  - `role`, `name`, `description`, `value`, `state` (checked, selected, expanded,
    enabled) or `live`: a paired node differs;
  - `order`: the OS reads the node at another place;
  - `focus`: the OS has keyboard focus on another node;
- the `element`, what the `inspector` and the `os` have, and a `message`.

Nodes pair by id first: the `#id` is UI Automation's AutomationId or AT-SPI's
`AccessibleId`. The rest pair by role and name in reading order. Some roles have no
platform counterpart and are accepted as the role that stands in for them: a switch is a
button with a toggle state, and on UI Automation a heading is text.

Keyboard focus is compared only while the window is the foreground/active one, because
UI Automation and AT-SPI report focus there only. A headless window never is, so `focus`
says why it wasn't compared.

On Linux, AccessKit puts the app on the accessibility bus only while the session's
`org.a11y.Status.ScreenReaderEnabled` is on (a desktop-wide setting that starts Orca on
GNOME). The reader never flips that setting; with it off, or when the accessibility bus
isn't running, `os_a11y` fails with a clear error. In an isolated session
(`dbus-run-session`, `GSETTINGS_BACKEND=memory`) you can enable it without touching your
desktop.

On macOS the tree is read inside the app, through NSAccessibility: the object graph
AccessKit's adapter hands VoiceOver, from the window's content view down. It needs no
Accessibility permission, which reading it from another process
(`AXUIElementCreateApplication`) would, so it works on CI machines and for headless
windows. Roles are named as VoiceOver presents them: `AXTextField` is `textbox`,
`AXCheckBox` with the `AXSwitch` subrole is `switch`, `AXGroup` with
`AXApplicationStatus` is `status`; `native` has the AX role, subrole, role description
and identifier (the `#id`). Elements VoiceOver passes over (`AXUnknown`: generic
containers and scroll areas) give way to their children. AX gives some roles another's:
a listbox is a list, an option or label static text, a list item a group. Focus is
compared only in the key window, the one AX reports focus in. AccessKit's macOS adapter
exposes no expanded state and no live setting, so those are reported as differences
wherever the inspector has them.

Reading turns the app's accessibility on, as a screen reader does. A window that last
drew with it off is drawn again first, and accessibility stays on afterwards.

Sample: in the controlled-form example (`apps/gpui/examples/getting_started/04_controlled_form.exs`),
each piece of standalone text (the heading, the field's visible label, the status line)
is a UI Automation Text element named by its text, as `aria_snapshot` lists it. Before
#102, GPUI's plain `<text>` had no AccessKit node, and `os_a11y` reported these three
as `missing`. The text box keeps "Display name" as its name.

```text
snapshot:
- text: Profile
- text: Display name (required)
- textbox "Display name" #display-name: Ada Lovelace
- button "Desktop notifications" #notifications [checked]
- button "Save" #save
- text: Saved
differences: []
```

## Tracing

A trace records what is done to the app, step by step, as Playwright's traces do. Start
one, drive the app, stop it:

```sh
mix gpui.inspect trace_start /tmp/profile-trace   # default dir: <user cache>/gpui/traces/<time>
mix gpui.inspect fill display-name "Grace Hopper"
mix gpui.inspect click save
mix gpui.inspect expect '{"text": "Saved", "exact": true}' visible
mix gpui.inspect trace_stop
```

Every command the endpoint handles in between is a step, whoever sends it (`mix
gpui.inspect`, an agent over `mix gpui.server`): its arguments, result or error,
duration and the action's verdict, the `Logger` warnings and errors emitted while it ran
and, for actions and assertions, a screenshot before and after (development builds;
otherwise the step says capture was unavailable) and the accessibility outline after.
`trace_start` takes `--name`, `--no-screenshots` and `--keep-eval` (below); one trace
records at a time. Each step also records what it cost: the frames each window drew
meanwhile with their times, and memory (see "Performance").

`trace_start --video` (`{"video": true, "fps": 10}` over the endpoint, `video: true` or
`[fps: 10, max_s: 120]` to `GPUI.Inspector.Trace.start/2`) also records the window
continuously, `fps` times a second (default 10, at most 30), headless windows too, in
development builds (it uses the screenshot capture). Frames go to disk as they are
taken, a frame that didn't change only lengthens the one before, and recording ends
after `video_max_s` seconds (default 120) or 512 MB of frames. When the trace stops they
become `video.png`, an animated PNG that browsers play like a video; the viewer shows it
beside the steps, each step marked with the time it started in it.

The directory holds:

- `trace.jsonl` — a header line, then one line per step, appended as each step
  finishes: a crash keeps every finished step;
- `shots/` — the screenshots, `0003-before.png` and `0003-after.png` for step 3, and a
  failed screenshot comparison's expected, actual and diff images in `0003/`;
- `video.png` — with `--video`, the window during the trace, as an animated PNG;
- `index.html` — a viewer to open in a browser, with no server and nothing fetched from
  the network: the trace's coverage first (per view, the bound events handled, those
  never handled with where they're bound, the elements never acted on), then each step
  with its screenshots, arguments, result or error, logs and frames drawn, failed steps
  expanded, and the video beside them;
- `flow.json` — the steps worth replaying (below);
- `coverage.json` — what the trace exercised and never touched (see "Coverage").

`index.html` and `flow.json` are written when the trace stops, and also when the app or
the endpoint goes away mid-trace. `GPUI.Inspector.Trace.write_report/1` writes them
again from `trace.jsonl` (and turns the video frames of a trace whose app crashed into
`video.png`). `mix gpui.server`'s dashboard lists recent traces and serves their
viewers.

Record a trace while exploring or reproducing a bug: the viewer shows what each step saw
and did, and the flow it writes turns the session into a regression test.

## Flows and smoke tests

A flow is JSON whose steps are the endpoint's commands with their arguments:

```json
{
  "name": "save profile",
  "steps": [
    {"cmd": "fill", "args": {"target": "display-name", "text": "Grace Hopper"}},
    {"cmd": "click", "args": {"target": "save"}},
    {"cmd": "expect", "args": {"target": {"text": "Saved", "exact": true}, "visible": true}}
  ]
}
```

A trace's `flow.json` keeps the steps that changed or checked the app and succeeded:
actions, `expect`, `settle`, `wait_for`, `menu` and `file_chooser` answers, `clock`
changes and `perf` marks. Looking (`aria_snapshot`, `find`, `screenshot`, ...), failed
steps and `reload` are left out, and so is `eval`, which runs whatever it is given,
unless the trace was started with `--keep-eval` (`{"keep_eval": true}`): use it when an
`eval` puts the test data in place that the later steps need. `trace_stop`'s `notes`
say how many `eval` steps were left out, and which.

A target that names an element by an id that looks generated (`draft-9f3c51d0…`, a UUID,
a long run of digits or random letters and digits:
`GPUI.Inspector.Locator.generated_id?/1`) is kept as sent: only the app knows whether
it changes between runs (a database key doesn't). A note names the step and suggests
the element's role and exact name, else its exact text, else the `nth` of those, as it
was when the step ran, to use if the id changes; when nothing else names it alone it
says to give the element a stable id. `trace_start --stable-targets`
(`{"stable_targets": true}`) writes the suggested target into `flow.json` instead,
except for a `count` assertion whose suggestion wouldn't match the same elements. A
replayed target that names nothing lists the closest elements in its error, an element
whose id was generated alike among them. Edit the flow freely.

`run_flow` replays one (`--trace DIR` records the replay, `--no-health` skips the health
check, `--update-screenshots` rewrites screenshot baselines that don't match,
`--step-timeout MS` stops a step still running after that long and fails the flow at
it; a step whose own `timeout` is longer gets that plus 5 s; `--secret FIELD` reads
`GPUI_SECRET_<FIELD>` from the environment, preferred, and `--secret FIELD=VALUE` passes
a value directly on the command line, where it is visible in the process list; repeatable):

```sh
mix gpui.inspect run_flow smoke/save_profile.json
GPUI_SECRET_PASSWORD=s3cr3t mix gpui.inspect run_flow smoke/login.json --secret password
mix gpui.inspect run_flow smoke/login.json --secret password=s3cr3t
```

### Masked inputs and `secrets`

Values in masked inputs (`UI.input masked={true}`) are never exposed by the inspector:
`layout`, `find`, `tree`, `aria_snapshot`, `expect`, `events`, MCP replies, `fill` /
`type` / `compose` results (including `effect.stub_calls` arguments), traces
(`trace.jsonl`, `index.html`, `flow.json`) and recorded flows never include the secret
text, and copy/cut inside a masked input do nothing (leaving both the clipboard and the
field text untouched). Masking checks fail closed: when the target cannot be resolved to
a plain element (unresolved or ambiguous target, missing layout, or error), input text
and `expect value:` values are redacted rather than logged or traced. The application
itself, `GPUI.Runtime.events/1`, and runtime subscribers still receive the real value.
(Note that `assigns/2` returns the root view's raw assigns map and `GPUI.Stub.calls/1` /
`stubs` return raw arguments passed across stubbed seams by design, so avoid calling
`assigns/2` or `stubs` in shared traces if your view stores or passes secrets directly.)

Masking is decided per event: if a user clicks a "show password" toggle to unmask the
field and types while it is unmasked, those keystrokes are recorded and replayed as
plain `fill` text.

When recording or tracing typing into a masked field, the step is written as a placeholder
with `"secret"` instead of `"text"`:

```json
{"cmd": "fill", "args": {"target": "password", "secret": "password"}}
```

Replaying a flow containing a secret placeholder raises an error naming the field unless
the caller supplies it via `secrets: %{"password" => value}` (`GPUI.Inspector.Flow.run/3`),
`"secrets": {"password": "..."}` (`run_flow` over the endpoint/MCP), or `--secret
password` (reads `GPUI_SECRET_PASSWORD`, preferred) / `--secret password=...` (visible in
the process list) on `mix gpui.smoke` and `mix gpui.inspect run_flow`. Supplied secrets
are never written to traces or failure reports. `mix gpui.gen.flow_test` turns secret
steps into `System.fetch_env!("GPUI_SECRET_<FIELD>")`.

Steps run in order and the first that fails stops the flow; the reply's `failed` names
it (`index` from 1, `cmd`, `args`, `error`). Around the flow the app's health is
compared (`health`): a runtime, session or display process that died or was restarted,
or an error logged while the flow ran, fails it even when every step passed; logged
warnings are reported. `passed` is the verdict.

`mix gpui.smoke` (in `gpui_dev`) is the regression runner: it launches the app with
inspection on, replays every flow in `smoke/` (or the files and directories given),
stops the app and exits non-zero when a flow failed, with JUnit output, retries and a
trace of each failing flow. Its lines and summary name a flow by its `name`, with its
file when that is named otherwise, so flows that share a name are told apart. A step
still running after `--step-timeout` (default 60 s) is stopped and fails its flow,
named like any failing step. See `mix help gpui.smoke`.

`gpui_dev`'s tasks (`gpui.smoke`, `gpui.monkey`, `gpui.record`, `gpui.server`) run in
the application's directory once the app depends on it, for development only; from a
GPUI checkout:

```elixir
{:gpui_dev, path: "../gpui/apps/gpui_dev", only: :dev, runtime: false}
```

(`{:gpui_dev, "== <version>", only: :dev, runtime: false}` from Hex). Without it they
run from the GPUI checkout's root, pointed at the app: `mix gpui.smoke APP/smoke --cwd
APP`, `mix gpui.monkey APP`.

## Recording a person's session

A trace records what the inspector does; a recording records what a person does with
the real mouse and keyboard, and turns it into a flow, as a browser test recorder does.
`mix gpui.record` (in `gpui_dev`) launches the app in a visible window and writes
`smoke/recording.json` (`--out`, `--name`) until you press Enter (or Ctrl-C) or close
the app. On a running app:

```sh
mix gpui.inspect record_start /tmp/session.json   # use the app, then:
mix gpui.inspect record_stop                      # {name, steps, path, flow}
```

What becomes a step:

- a press and release: `click` (`button: "right"`, held `modifiers`), the second of a
  double click turns it into `dblclick`; a press that moved is a `drag` from where it
  started to where it ended (both with `position`); on a slider the click keeps its
  `position` too;
- typing into an input: one `fill` with the text the input ended up showing (edits,
  Backspace, arrows, the primary shortcuts, dead keys and an input method's compositions
  inside it included; a run that leaves a line break in it replays its keys instead,
  compositions as `compose` steps); typed text elsewhere: one `type`;
- other keys: `press`, with the platform's command modifier written `primary`
  (`primary-s`), so the flow replays on every platform, as the keyboard sent them: a key
  pressed and released with nothing in between is one `press`, with the `repeat` count
  of the auto-repeats right after it; when a click or other input comes while it is
  down, its `press` has `release: false`, its later repeats are `held: true` presses
  (one per run with the same keystroke and window, at most 60 s each) and its release a
  `held: true` press or the end of the last run. A repeat replays as a repeat, so a
  once-per-press shortcut runs as often as it did;
- wheel turns over one scrollable area: one `scroll` with their sum;
- the clicks or keys that chose another option in a select or combobox: one
  `select_option`;
- files dragged in from the file manager and dropped: `drop_files`;
- a system file dialog's answer: `file_chooser` with the paths (or `cancel`), queued
  before the step that opened the dialog.

A step's target is the element's `#id` when that names it alone, else its role and
exact name, else its exact text, else the `nth` of its role and name (counting the items
a virtual list doesn't draw, as replaying it does), else the point. `record_start
--stable-targets` (`{"stable_targets": true}`) puts an id that looks generated after all
of those but the point, for an app whose ids change between runs.
Each input is matched against the window as drawn when it arrived. Input the inspector
sends (`click`, `fill`, ..., or a flow being replayed) is never recorded, and a
headless app's windows get no real input, so `record_start` refuses one. The flow file
is rewritten as the recording grows, so a session that ends abruptly keeps its steps.
Replay it with `run_flow` or `mix gpui.smoke`, and add `expect` steps for what should
hold. From Elixir: `{:ok, recorder} = GPUI.Inspector.record_start(runtime, path: ...)`,
`GPUI.Inspector.record_stop(recorder)`.

### As an ExUnit test

A flow can also become an ExUnit test, for an app that keeps its tests in ExUnit, as a
browser test recorder's code generator writes a test file from a recording.
`mix gpui.gen.flow_test` (in `gpui_dev`) writes one from any flow file (a recording, a
trace's `flow.json`, a smoke flow):

```sh
mix gpui.gen.flow_test smoke/save_profile.json               # test/e2e/save_profile_test.exs
mix gpui.gen.flow_test smoke/save_profile.json --app MyApp.App --module MyApp.ProfileTest
GPUI_HEADLESS=1 mix test --only e2e test/e2e/save_profile_test.exs
```

```elixir
# Generated from the GPUI flow smoke/save_profile.json.
# Run it with the windows kept off the screen: GPUI_HEADLESS=1 mix test --only e2e
defmodule MyApp.SaveProfileTest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector

  @moduletag :e2e

  setup do
    %{runtime: start_supervised!(MyApp.App)}
  end

  test "save profile", %{runtime: runtime} do
    Inspector.fill(runtime, %{role: "textbox", name: "Display name"}, "Grace Hopper")
    Inspector.click(runtime, "save")

    assert %{pass: true} =
             Inspector.expect(runtime, %{text: "Saved", exact: true}, visible: true)
  end
end
```

The test starts the app (`--app`, by default the project's only `GPUI.Application`;
`--args` gives its mount argument as Elixir source) as a supervised runtime on the native
display, and makes one `GPUI.Inspector` call per step, in order, with the same targets:
an id, label or text as a string, a point as `{x, y}`, a selector as a map. Each
`expect` is an `assert`, so a failing one reports what it expected and observed last
at its line. An `eval` step's code is written into the test as it is, with `runtime`
bound; steps that only look (`aria_snapshot`, `find`, ...) are kept as comments, and a
step that changes or checks the app but has no `GPUI.Inspector` call in the generator
fails the export naming it rather than being skipped. An app that starts its own
runtime when the project starts shouldn't do so in the test environment, or the test
drives a second copy. From Elixir:
`GPUI.Inspector.Flow.Codegen.to_exunit(flow, app: MyApp.App)`.

## Monkey testing and parallel runs

`mix gpui.monkey [APP_DIR] --duration 5m --seed N` (in `gpui_dev`) launches the app
headless and does random things to it, from its accessibility tree, until the time is
up or something breaks: an error logged, the app exiting, a dead runtime process or a
command that never returns. It writes a trace and a `flow.json` of the steps that did
something up to the failing one, and prints the seed and the failing step; the same
seed picks the same actions. `--setup FLOW.json` (repeatable) replays flows on each
instance before the first random step, to put test data in place (`eval` steps calling
the app's own functions) or start from a screen; the run stops naming one that fails,
and the `flow.json` begins with their steps. `--exclude` keeps it away from destructive
buttons and from select options (it then never types or presses keys into that select),
`--window` to one window, `--jobs N` runs N instances. `mix gpui.smoke --jobs N`
replays flows on N headless instances at once, each with its own data directories.

## Coverage: what testing never touched

`coverage` says what a run exercised and what it didn't, so an agent can see which
handlers, controls and screens its flows, monkey runs or exploring never reached:

```sh
mix gpui.inspect coverage start              # count from now ([NAME], --cover)
mix gpui.inspect click save                  # ... drive the app ...
mix gpui.inspect coverage                    # the report so far ([NAME], --out FILE)
mix gpui.inspect coverage stop               # the report, and stop counting
```

From `start` on, every tree the app renders and every event its views handle is
counted. The report, per window root view module (`views`):

- `events`: each `phx-*` event the view binds (`bindings`, the attribute without
  `phx-`; `command` for a window command), where its templates bind it (`locations`,
  each a `file` and `line`), whether a rendered tree bound it (`rendered`), how many
  `elements` bind it and how often it was `handled` (with its `types` and the `errors`
  its handler raised);
- `never_handled`: bound events nothing reached, each with its `event`, `bindings`,
  `rendered`, the `file` and `line` it is first bound at and all its `locations`;
- `never_acted`: elements with handlers none of whose events ran, each with its `tag`,
  `label` or `text`, `events` and a `target` (`#id`) to act on;
- `handled_unbound`: events handled that no template bound (sent by code).

A view's events are those the trees its windows rendered bound and those its templates
name: `~GPUI` records each `phx-*` attribute given a literal name, with its file and
line, when it compiles (`GPUI.Template.bindings/1` lists a module's, and those of the
components it calls), so an event bound only in an `:if`/`:else` branch or a `:for` that
never rendered is listed too (`rendered: false`), with where it is bound. A name built
in braces (`phx-click={"open-" <> id}`) is known once a tree renders it, with no
location. Templates in other modules count when they are called as components
(`<Toolbar.render>`, `<Toolbar.button>`) or once they render.

```json
{"event": "delete", "bindings": ["click"], "rendered": false,
 "file": "lib/my_app/editor_view.ex", "line": 42,
 "locations": [{"file": "lib/my_app/editor_view.ex", "line": 42}]}
```

`file` is relative to the directory the module was compiled in: in an umbrella, the app's
directory (`lib/my_app/editor_view.ex`); for a script, the directory `mix run` ran in.
Reports from before locations (their `never_handled` lists event names) still merge and
show in a trace's `index.html`, without locations.

`never_rendered` lists the app's view modules (`use GPUI.View`, from its OTP application
and the loaded modules) that were never a window's root, `summary` counts it all and
`summary_line` says it in one line:

```text
Coverage: 2/3 views rendered, 7/12 bound events handled, 15/20 elements with handlers
acted on; never handled: delete (lib/my_app/editor_view.ex:42), export (Editor); never
rendered: Settings
```

Events are matched by name within a view, so elements that bind the same event count as
acted on together. Bindings the layout fires itself (`phx-bounds-change`,
`phx-viewport-change`, `phx-geometry-change`, `phx-range-geometry-change`, `phx-range`,
`phx-hit-test`) are listed with `observer: true` and never count as untouched.

While collecting, a view keeps at most 1000 distinct elements and as many bound event
names seen in what it rendered (an element without an `id` whose text changes counts as
a new one each time); `capped: true` says some were left out. Bindings found in the
view's templates are added on top when the report is built, and a merged report holds
the union of its instances'.

`coverage start --cover` (`{"start": true, "cover": true}`) also runs the app's compiled
modules under Erlang's `:cover`: `cover.modules` gives each module's executable `lines`,
how many ran since the start, the `uncovered_lines` and the `functions_never_called`,
`cover.total` the sum. The modules are cover-compiled the first time a collection asks
and run instrumented, slower, until the app stops: unloading them would kill the
processes running in them, so stopping a collection leaves them as they are. Collections
with `--cover` run side by side, each counting from its own start, and a `:cover`
already running (`mix test --cover`) is used with its counts left alone. Modules defined
in a script have no compiled file to cover. Collections are named (`start: NAME`, then
`since: NAME` or `stop: NAME`; starting a name again starts it over), so one can count a
whole session and another one step of it.

Every trace writes its own `coverage.json` when it stops (`trace_start --cover` adds
`:cover`), so `mix gpui.monkey`'s trace has one and prints its summary line.
`mix gpui.smoke` collects over the whole run, merges what every instance (`--jobs`)
saw into `ARTIFACTS/coverage.json` and prints the line after the flows (`--cover` too).
An instance that dies loses what it collected; the one started in its place collects
from then on. A run that collects nothing leaves no `coverage.json`.
From Elixir: `GPUI.Inspector.Coverage.start(runtime)`, `report(runtime)`,
`stop(runtime)`.

## From Elixir

```elixir
runtime = hd(GPUI.Inspector.runtimes())
GPUI.Inspector.layout(runtime)
GPUI.Inspector.drag(runtime, "grip-3", {640, 410}, steps: 20)
GPUI.Inspector.drop_files(runtime, "attachments", ["/tmp/report.pdf"])
GPUI.Inspector.fill(runtime, [role: "textbox", name: "Title"], "Invoice 8")
GPUI.Inspector.press(runtime, "primary-s")
GPUI.Inspector.compose(runtime, "title", "にほん")
GPUI.Inspector.compose(runtime, "title", "日本", commit: true)
GPUI.Inspector.expect(runtime, "status", text: "Saved")
```

Traces and flows work without the endpoint too, with the protocol's commands:

```elixir
{:ok, trace} = GPUI.Inspector.Trace.start(runtime, path: "tmp/trace")
GPUI.Inspector.Trace.run(trace, "fill", %{"target" => "display-name", "text" => "Ada"})
%{flow: flow_file} = GPUI.Inspector.Trace.stop(trace)

{:ok, flow} = GPUI.Inspector.Flow.load(flow_file)
%{passed: true} = GPUI.Inspector.Flow.run(runtime, flow)
```

## What is visible

Layout covers every element, text run and image, and the controls of `GPUI.UI`
(buttons, inputs, checkboxes, selects, comboboxes, switches, drop targets) by their
`id`. Elements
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

See `GPUI.Inspector.Server` for the commands and their arguments. A request with
`"trace": false` stays out of a trace being recorded, for tools that poll the app.
