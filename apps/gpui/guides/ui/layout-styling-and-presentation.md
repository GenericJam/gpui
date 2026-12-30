# Layout, styling, and presentation

Static design values use Tailwind-compatible classes. Runtime-derived native
geometry uses explicit bounded attributes rather than dynamic CSS expressions.

## Ordinary positioning versus anchored layers

The default positioning model remains HTML-like composition with
Tailwind-compatible classes. Keep content in the ordinary element tree whenever
normal layout and paint order are sufficient:

```elixir
<div class="relative w-full h-full">
  <div class="absolute top-2 right-2">...</div>
</div>
```

Use the neutral `<layer>` primitive only as a native top-layer/portal escape
hatch when content must paint after its ancestors or remain fitted to the native
window. A layer accepts exactly one child and does not own open state,
dismissal, focus, or menu behavior. It is not a replacement for `relative`,
`absolute`, or inset utilities.

```elixir
<layer
  id="completion-popup"
  anchor="bottom_left"
  position_mode="window"
  position_x={assigns.anchor_x}
  position_y={assigns.anchor_y}
  offset_y={6}
  fit="snap_with_margin"
  margin={8}
  priority={10}
>
  <div class="w-[320px] rounded-md bg-slate-800">...</div>
</layer>
```

All static presentation inside the layer—dimensions, spacing, colors, borders,
and typography—still belongs in classes. Runtime-derived native geometry stays
in explicit attributes such as `position_x` and `position_y`.

`position_mode="window"` interprets `position_x` and `position_y` as native
window-relative pixels. `position_mode="local"` interprets them relative to the
layer's normal tree location; omitted coordinates use that location directly.
Anchors identify which corner or edge-center of the child meets the position.
The fit strategy either switches anchors when possible, snaps to the window, or
snaps with a uniform margin. Priority is bounded to `0..1024`; it maps to GPUI's
deferred paint order rather than pretending to be CSS `z-index`. Consequently,
`z-*`, `fixed`, and similar CSS utilities remain unsupported instead of being
mapped to different GPUI behavior. Enum values retain the project's established
underscore convention (`bottom_left`, `snap_with_margin`), while element
composition and static styling remain HTML/Tailwind-like.

## Motion

Ordinary containers support bounded entrance motion with a stable `id` and a
monotonic request token:

```heex
<div
  id="saved-notice"
  motion_request={assigns.saved_notice_motion}
  motion_duration={180}
  motion_easing="ease_out"
  motion_from_opacity={0.0}
  motion_from_y={8}
>
  ...
</div>
```

The native display interpolates opacity and x/y offsets in template points to
the ordinary destination presentation. Reusing the token does not restart the
animation. Motion respects GPUI's reduced-motion preference and emits no
completion event; application behavior must not depend on presentation timing.
See [Decision: declarative native motion](declarative-motion.html)
for bounds, ownership, interruption, and remote-display behavior.

## Element bounds

Ordinary containers can opt into asynchronous native bounds events when a
consumer needs to anchor a layer to actual layout rather than guessed
coordinates:

```elixir
<div id="completion-anchor" phx-bounds-change="anchor-bounds-changed">
  ...
</div>
```

The event includes the stable element ID and window-relative geometry in
template points:

```elixir
%{
  type: :bounds,
  value: %{
    id: "completion-anchor",
    x: 240.0,
    y: 118.0,
    width: 96.0,
    height: 28.0,
    coordinate_space: "template_points"
  }
}
```

Every observer that paints reports, however many there are; an observer reports
again only when its geometry changes, and one that leaves the tree is forgotten,
so it reports afresh when it comes back.

Template points are the units the template's own lengths are in. A native
display's `:ui_scale` multiplies every template length into window points, so
a `w-[96px]` element is 96 template points wide at any scale and 144 window
points wide at a scale of 1.5. Geometry the application hears (bounds, transfer
positions, pointer positions and text geometry) is in template points, ready to
feed back into the template; the inspector works in window points. At the
default scale of 1 the two are the same. A window's `size` and `min_size` are
template points too: it opens at its size times the scale, and a window smaller
than its minimum size at a new scale grows to it (only to its minimum: its
content lays out at the new scale in the room it has). When the scale drops
again, a window the scale grew goes back to the size and place it had before
(cut to the work area only if it no longer fits there), unless the user resized
or moved it since: then it stays as they left it. The system resizing it for a
new display scale (DPI) in place doesn't count as the user's change; dragging it
to another screen does.

Neither ever takes a window off the screen. A window opens no larger than the
work area of the screen it opens on (the screen less taskbars, docks and
panels), less a margin of 8 points at every edge and 40 points of room for a
title bar the system draws (none with `:content` chrome), with its frame
centered in it (on X11 without a window manager, as on a bare Xvfb, there is
no title bar and the content is centered). A window that grows to its minimum
at a new scale grows only as far as a window opening there would be, keeping
the same room, and moves back onto the work area, 8 points in from the edges
it crossed, if it has to (on Wayland, where the compositor places windows, it
only grows). The minimum the user can resize the window to follows the scale
on macOS, Windows and X11; on Wayland it stays the one the window opened with.
`GPUI.Inspector.windows/1` reports each window's `size` now, in window points,
and its `screen` position now, after GPUI has moved it.

`ui_scale: :system` follows the operating system's text size setting
(`GPUI.Display.Native.system_text_scale/0`: Windows' Text size, macOS's
Accessibility text size, GNOME's text scaling factor or KDE's font size): the
display starts at it and lays every window out again when the user changes it.
Each window's root view hears `handle_info({:ui_scale, scale}, assigns)` when the
scale changes, whatever changed it. Under GNOME's X11 session the window scale
already holds the text scaling factor the session started with (through
`Xft.dpi`), so the UI scale is only the rest: 1.0 at start.

On Linux the setting is read, and changes to it heard, through the XDG desktop
portal (xdg-desktop-portal's `org.freedesktop.portal.Settings`), which GNOME and
KDE sessions run. Without it the app reads the setting once, when it starts
(GNOME's with `gsettings`, KDE's from `kdeglobals`), and doesn't see it change.
xdg-desktop-portal offers Settings only with a backend for the session: outside a
GNOME or KDE session, or with `XDG_CURRENT_DESKTOP` unset, name one in
`~/.config/xdg-desktop-portal/portals.conf`:

```ini
[preferred]
default=gnome;gtk
```

Observation is opt-in and requires a non-empty `id`. Native events are emitted
only after layout, deduplicated while geometry is unchanged, and updated after
rerender or resize. The event is asynchronous; it does not expose GPUI layout
IDs or provide a synchronous measurement NIF. Use the resulting geometry as
runtime `<layer>` coordinates while keeping static presentation in classes.

## Scrolling

`<scroll>` is the scrolling container: its content scrolls vertically with the
wheel or trackpad, and a scrollbar shows while the content is taller than the
view. The scrollbar takes a 10-point gutter on the right (UI-scaled) only then;
dragging its thumb scrolls, and a press above or below the thumb pages.
`scrollbar={false}` leaves it out.

`scrollbar="always"` draws it over the content instead, so the content keeps the whole
width and nothing moves when it starts to overflow: a thumb 6 points wide, 4 from the
right edge and 6 from the ends, in the theme's `scrollbar_thumb` colour
(`scrollbar_thumb_hover` under the pointer). In a view under 24 points high it comes
closer to the ends. The pointer on it hovers and presses nothing of the content under it,
but the wheel scrolls and files can be dropped there. The scrollbar in the gutter is a faint shade
of the text's colour, unless the app gives a `scrollbar_thumb` of its own.

```elixir
<scroll
  id="pages"
  class="flex flex-col w-full h-[400px]"
  phx-scroll="pages_scrolled"
  scroll_request={assigns.scroll_request}
  scroll_to={assigns.scroll_to}
>
  ...
</scroll>
```

`phx-scroll` reports where the container is, in template points:

```elixir
%{
  type: :scroll,
  event: "pages_scrolled",
  value: %{offset_y: 120.0, max_offset_y: 1600.0, viewport_height: 400.0, content_height: 2000.0}
}
```

The first report comes with the first frame; later ones when the offset or the
sizes change, at most one every 50 ms while they keep changing, and the last
change of a burst always arrives. `offset_y` is 0 at the top and `max_offset_y`
at the bottom.

The view moves the offset with `scroll_request`: each new value (a counter
above 0) scrolls once, to `scroll_to` — `"top"`, `"bottom"`, or the `id` of a
`div`, `button` or other container inside, scrolled just far enough to show it
whole (its top when it is taller than the view) — or, without `scroll_to`, to
`scroll_top` points from the top. Offsets past the content stop at its end; an
`id` no element inside has scrolls nowhere. Rendering the same request again
leaves the offset where the user put it, so restoring a position or resetting a
list on a filter change is one increment:

```elixir
def handle_event("filter", %{value: filter}, assigns),
  do: {:noreply, %{assigns | filter: filter, scroll_to: "top", scroll_request: assigns.scroll_request + 1}}
```

A container keeps its offset for as long as it is rendered: one left out of a
frame (a hidden tab, a closed panel) starts at the top when it comes back. Give
it an `id` so the offset follows it when the elements before it change; without
one it is keyed by its position in the tree. The state belongs to its window.

## Styling

Templates normalize a constrained Tailwind-compatible vocabulary into typed
native style attributes. Static layout and design values should use classes;
reserve `style` for runtime values that cannot be known in the template.

Views import compile-time hexadecimal color sigils for explicit style values:

```elixir
style={[background: ~RGB"0f172a", border_color: ~RGBA"ffffff1a"]}
```

`~RGB` accepts three or six hexadecimal digits; `~RGBA` accepts four or eight.
The sigil name replaces the leading `#`, and short literals expand each digit.
They produce the same `{:rgb, value}` and `{:rgba, value}` values accepted by
the canonical style schema.

Supported groups include:

- flex display, direction, wrapping, alignment, growth, shrink, the
  `flex-1`, `flex-auto`, `flex-initial`, and `flex-none` shorthands, and basis
  values such as `basis-1/2` or `basis-[240px]`;
- relative and absolute positioning with pixel, percentage, fractional, full, or
  `auto` insets through `inset-*`, `inset-x-*`, `inset-y-*`, `top-*`,
  `right-*`, `bottom-*`, and `left-*`; numeric and arbitrary pixel/percentage
  insets also accept Tailwind's leading-negative form;
- foreground, background, and border colors from the complete Tailwind CSS
  3.4.17 default palette, plus `black`, `white`, and `transparent`; named colors
  accept percentage alpha modifiers such as `bg-black/40` and
  `text-slate-300/70`;
- bounded arbitrary hexadecimal colors in three-, four-, six-, or eight-digit
  form, such as `bg-[#abc]`, `text-[#abcd]`, and `border-[#101828]`; arbitrary
  colors also accept percentage alpha modifiers;
- typography, weight, line height, alignment, whitespace, ellipsis/truncation,
  and opacity, including safe arbitrary pixel and numeric values;
- padding, margin, and gaps (`gap-*`, and `gap-x-*` / `gap-y-*` for the column
  or row gap alone) using Tailwind's numeric spacing convention where one unit
  is four pixels, including decimal values such as `gap-1.5`, or arbitrary
  pixels such as `gap-x-[10px]`;
- width, height, and minimum/maximum dimensions using spacing values, arbitrary
  pixels, percentages, or fractions such as `w-1/2`;
- borders, border colors, and radius, including exact arbitrary pixel radii;
- `tabular-nums`: digits of one width, so numbers line up in columns, in fonts that have
  them (the OpenType feature `tnum`); it holds for all text inside the element, rich text
  and inputs included, and `normal-nums` ends it; both leave other font features alone;
- `shadow-none`: no shadow on a component that has one of its own (`UI.input`, a dialog);
- hidden overflow clipping and native cursor feedback. With `rounded-*`,
  `overflow-hidden` also rounds the corners of pictures and backgrounds that fill
  the element's corners and clips lines painted inside it (`UI.paint`) to its
  rounded shape (text, icons, and pictures or backgrounds larger than the element
  are clipped to its rectangle), and `rounded-*` on an `img` rounds the picture.

```elixir
<div class="relative flex flex-1 basis-1/2 min-h-0 gap-1.5 p-4 overflow-hidden bg-[#101828]">
  <text class="absolute top-2 right-2 text-[#94a3b8] text-xs">Draft</text>
  <text class="truncate text-[#f8fafc] text-[13px] leading-[18px] font-semibold">
    Settings
  </text>
</div>
```

`<list>` and `<item>` carry no hidden flex, gap, or padding policy; declare
layout explicitly with classes. `<span>` is likewise a neutral container.

Use the semantic `<scroll>` element for scrolling. An overflow utility is not
accepted as a substitute because GPUI scrolling requires native scroll state and
behavior. Unsupported variants and CSS expressions, such as `disabled:*`,
`mx-auto`, or `w-[calc(...)]`, follow `GPUI.Tailwind`'s configured unknown-class
policy instead of being silently reinterpreted. Programmatic trees explicitly
import helpers such as `GPUI.Builder.style/3`, `GPUI.Builder.px/1`, and
`GPUI.Builder.rgb/1`.

### State styles

Containers (`div`, `button`, `scroll` and the other container tags, and components
made of them such as `UI.field`) change how they paint while they are hovered,
pressed or focused, with Tailwind variants. `UI.*` controls drawn natively
(`UI.button`, `UI.input`, `UI.select`…) paint their own hover, pressed and focus
states and don't take these.

| Variant | Holds while |
| --- | --- |
| `hover:` | the pointer is over the element and nothing in front of it takes the pointer |
| `active:` | the element is pressed (from the press until the button is released) |
| `focus:` | the element has keyboard focus |
| `focus-visible:` | the element has focus and the last input was the keyboard (Tab, arrows), not a click |
| `focus-within:` | the element or something inside it has focus |
| `group-hover:` / `group-active:` | the nearest ancestor marked `group` is hovered / pressed |
| `group-hover/<name>:` / `group-active/<name>:` | the nearest ancestor marked `group/<name>` is |

A variant takes one class that only paints: a background (`bg-*`), a text colour
(`text-<colour>`, which the text inside inherits), a border colour
(`border-<colour>`), `opacity-*`, or `visible` / `invisible`. A state never moves
anything, so layout classes in a variant (`hover:p-2`, `focus:border-2`,
`active:text-sm`) are unsupported classes, reported under the unknown-class
policy with what a variant accepts. An element follows one group for
`group-hover` and one for `group-active`.

`invisible` hides an element but keeps its place, so a group can reveal actions
without the row changing size, as Zed's row actions do:

```elixir
<div class="group/row flex items-center gap-2 px-2 h-[32px] hover:bg-slate-100">
  <text class="flex-1 truncate">{assigns.name}</text>
  <button class="invisible group-hover/row:visible hover:bg-slate-200 active:bg-slate-300"
          phx-click="remove">Remove</button>
</div>
```

`focus:` and `focus-visible:` hold on elements that take focus: a control that
answers `phx-click` with a button-like role (`<button>`, a link, a tab, a list item)
or one with a focus contract (`phx-focus`, `phx-blur`, `focus_request`).
`focus-within:` holds on any container; one that doesn't take focus itself keeps
it where it is when clicked, so a click on the padding around a field leaves the
field focused.

Keyboard controls show a focus ring while they have keyboard focus: a 2-point ring
drawn inside the element over its background, so focusing it moves nothing. An
element's own `focus-visible:` style replaces the ring.

Classes build the `states` style, which `style` takes directly (with the `group`
style, `true` for an unnamed group or its name); see `GPUI.StateStyle`:

```elixir
style={[
  group: "row",
  states: %{
    :hover => %{background: ~RGB"f1f5f9"},
    {:group_hover, "row"} => %{visibility: :visible}
  }
]}
```

The inspector lists an element's state styles in `states` and the ones that hold
now in `interaction`; `hover`, `down` / `up`, Tab and `focus` drive them and
`expect … interaction: "hover"` asserts them (see `GPUI.Inspector`).

## Themes

The component theme belongs to the process-global native display environment and
refreshes every open native window:

```elixir
{:ok, display} = GPUI.Display.Native.start_link(theme: :dark)
:ok = GPUI.Display.Native.set_theme(display, :light)
```

### Your own colours

`theme_colors` replaces colours of the light and the dark theme, so tables, inputs,
dialogs, progress bars and scrollbars match the app:

```elixir
display_opts: [
  theme: :light,
  theme_colors: %{
    light: %{primary: 0x0F766E, input: 0x99B8B4, table_selected: 0x0F766E},
    dark: %{primary: 0x2DD4BF, input: 0x3F5F5B, table_selected: 0x134E4A}
  }
]
```

The display keeps both sets: `set_theme/2` applies the ones of the mode it switches to,
in windows that are already open too. A colour you don't give stays the theme's own.
Values are `0xRRGGBB`. An unknown name, or a value outside `0..0xFFFFFF`, stops the
display from starting with an error that names it.

The theme is shared by every native window in the VM, whichever display opened it: the
last display to apply a theme sets the colours for all of them, and they stay after it
stops. `theme: :light` or `:dark` without `theme_colors` brings the default colours back;
a display started with neither option keeps the ones in use.

| Name | Colours |
| --- | --- |
| `background`, `foreground` | windows, dialogs, accordions and light-mode inputs, and their text; also the sidebar, status bar and selected tab |
| `border` | borders of dialogs, menus, tooltips, tabs, accordions, the sidebar and status bar, separators, and table lines without a `table_row_border` |
| `input` | borders of inputs, selects, checkboxes and default buttons, and in dark mode the tint inside them |
| `ring` | the border of a focused input and the keyboard focus ring |
| `caret`, `selection` | an input's caret and selected text; the selection is drawn see-through (at most 30 %) |
| `primary`, `primary_foreground` | primary buttons, checked checkboxes, switches and radios, sliders, links |
| `secondary`, `secondary_foreground` | secondary buttons, switches that are off, the item the pointer is over in menus, selects and the sidebar, and the table header without a `table_head` |
| `muted`, `muted_foreground` | the bar behind tabs; placeholders, descriptions and other quiet text |
| `popover`, `popover_foreground` | menus, select and combobox lists, the text typed in a combobox's search field, and tooltips |
| `danger`, `danger_foreground` | danger buttons: a tint of `danger` with `danger` text. `danger_foreground` is text on solid `danger`, which no `GPUI.UI` component draws today |
| `progress_bar` | progress bars; `primary` when not given |
| `overlay` | the layer behind a dialog, as see-through as the theme's own without an `overlay_opacity` |
| `scrollbar`, `scrollbar_thumb`, `scrollbar_thumb_hover` | the track of scrollbars, `<scroll>`'s too (see-through when not given), their thumb, and the thumb under the pointer (`scrollbar_thumb` when only that is given) |
| `table_head`, `table_head_foreground` | the header of `UI.data_table` |
| `table_head_border`, `table_row_border`, `table_selected_border` | the lines of `UI.data_table`: under the header (`table_row_border` when not given), under the rows, and under the selected row (the row's own line when not given) |
| `table_selected`, `table_selected_foreground` | the selected row of `UI.data_table`; its text is white or near black, whichever reads better on `table_selected`, when not given |

Hover and pressed shades follow the colour they belong to.

`overlay_opacity`, a number from `0.0` to `1.0` in the same maps, sets how much the layer
behind a dialog hides: `%{overlay: 0x0E131B, overlay_opacity: 0.5}`. The theme's own is
about 0.05 in light and 0.2 in dark.

See `GPUI.UI` for the complete option-level API and
[Overlays and menus](overlays-and-menus.html) for named-slot components.
