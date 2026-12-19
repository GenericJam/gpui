# Templates and elements


`GPUI.UI` provides controlled Elixir components backed directly by
`gpui-component`. Components build ordinary `%GPUI.Element{}` data; the native
display owns GPUI entities, callbacks, focus, and transient interaction state.

The native display renders element trees up to 220 elements deep. It rejects a deeper
tree with `"native_tree_too_deep"`: the runtime logs the rejected update (so
`GPUI.Inspector.Log` and the inspector's health show it) and the window keeps showing
the previous frame.

## Aliases and templates

Component aliases are resolved from the calling module:

```elixir
alias GPUI.UI

~GPUI"""
<div class="flex flex-col gap-4 p-4">
  <UI.button id="save" label="Save" variant="primary" phx-click="save" />
  <UI.checkbox
    id="remember"
    label="Remember me"
    checked={assigns.remember}
    phx-change="remember_changed"
  />
</div>
"""
```

## Conditional and repeated elements

`:if`, `:else` and `:for` work on elements, components and slot entries:

```elixir
~GPUI"""
<div class="flex flex-col gap-2">
  <text :if={assigns.problem}>{assigns.problem}</text>
  <UI.button
    :for={file <- assigns.files}
    :key={file.path}
    label={file.name}
    phx-click="open_file"
  />
  <.empty_state :if={assigns.files == []} />
</div>
"""
```

- `:if={expr}` renders the element only when `expr` is truthy; otherwise it leaves
  nothing in its place.
- `:for={pattern <- enumerable}` renders the element once per item. The pattern can
  destructure (`:for={{name, count} <- counts}`) and its variables are visible in the
  element's attributes and children. An `:if` on the same element filters the items:
  it is evaluated per item, after the `:for`.
  `:for` takes one generator and no filters: write `:for={a <- items} :if={a > 1}`
  rather than `:for={a <- items, a > 1}`.
- `:else` renders the element when the `:if` sibling right before it (blank lines
  aside) renders nothing. `:else :if={expr}` continues the chain, and `:else :for={...}`
  repeats the fallback:

  ```elixir
  <text :if={status == :saving}>Saving…</text>
  <text :else :if={status == :saved}>Saved</text>
  <text :else>Not saved yet</text>
  ```

- `:key={expr}`, with `:for`, gives each repeated element its `id` (converted with
  `to_string/1`), in the place of the `:key` attribute, so the element is the same term
  as one written with `id={to_string(expr)}` there. Native controls are matched across
  renders by id, so keyed items keep their state (focus, scroll position, an open list)
  when the list reorders or when unrelated assigns change.

  Keys must be unique among the items and not `nil`. Where keys are strict, a key that
  is `nil`, or the same as another item's, raises `ArgumentError` naming the template's
  file and line. Keys are strict by default when the app runs under Mix in the `:dev`
  or `:test` environment, so the mistake is loud where it gets fixed; in a release or
  under `MIX_ENV=prod` they are not, so data with a repeated key doesn't take the view
  down. There the render logs one warning per template (file and line) and still shows
  every item:

  - the first item with a key keeps it as its id; each later item with the same key
    gets the first free `key~2`, `key~3`, ... (never another item's key), so no row of
    the data goes missing, ids stay unique, and the same data always gets the same ids;
  - each item whose key is `nil` gets the first free `nil~1`, `nil~2`, ... in item
    order (never another item's key or derived id), so components such as `UI.button`
    and focusable elements, which need an id, render too.

  Set it explicitly with `config :gpui, :strict_keys, true` (or `false`).

To repeat or show a group of siblings without wrapping them in an element (which would
change the layout), put them in a `<template>`. It takes only `:if`, `:else` and `:for`,
and its children take its place in the parent:

```elixir
<div class="flex flex-wrap items-center gap-x-1">
  <template :for={{crumb, index} <- Enum.with_index(assigns.crumbs)}>
    <text :if={index > 0}>/</text>
    <UI.button id={"crumb-" <> crumb.id} label={crumb.name} phx-click="open_crumb" />
  </template>
</div>
```

They build the same elements as a `for`, or an `if ... else: []`, spliced in with
`{...}`. On a template's root, `:for` (or a `<template>`) makes the template return a
list of elements, not one element, and a false `:if` makes it `[]`; a parent template
splices either in like any other child. Misuse is a compile error: `:for` without a
generator, with several or with a filter, `:key` without `:for`, `:key` together with
`id`, `:key` on a slot entry or a `<template>`, `:else` that doesn't follow an `:if`
sibling, attributes other than directives on a `<template>`, a directive given a string
instead of `{expr}`, a repeated directive, and any other `:`-attribute.

## Tags and components

Lowercase tags are renderer primitives such as `div`, `text`, `input`, and
`img`. Native components are always called through `GPUI.UI` or
`GPUI.UI.Overlay`; internal tags such as `<ui_button>` are rejected at template
compile time instead of bypassing their public builder contracts. Duplicate
attributes and unknown tags are also compile errors.

Component events use `phx-*` attributes because the template and callback
vocabulary intentionally follows Phoenix conventions familiar to Elixir users;
there is no Phoenix process or browser event behind them. The attribute value is
a stable application event name delivered to the `GPUI.View` `handle_event/3`
callback.

As with `phx-click` in LiveView, a click reaches only the innermost element with
`phx-click` under the pointer: a button inside a clickable row clicks the button, not
the row as well. `GPUI.Inspector.at/3` reports that element as the point's `click`
handler.

A pointer click made while modifier keys are held carries them in the event
value, so selection surfaces can implement Shift-click and Command/Control-click
without tracking keyboard state:

```elixir
def handle_event("page_clicked", %{value: %{modifiers: modifiers}}, assigns),
  do: {:noreply, extend_or_toggle(assigns, modifiers)}

def handle_event("page_clicked", _event, assigns),
  do: {:noreply, select_only(assigns)}
```

Modifiers are listed in the order `:primary`, `:ctrl`, `:alt`, `:shift`.
`:primary` is Command on macOS and Control elsewhere; `:ctrl` is reported only
on macOS. Unmodified clicks, keyboard activation, and accessibility actions
carry no value. `GPUI.Test.click(runtime, "page_clicked", modifiers: [:shift])`
dispatches the same shape in tests.

Every native component requires a stable, non-empty string `id`. Component
builders reject unknown options and validate schema-backed attributes and event
names before a snapshot reaches any display, including `GPUI.Test.Display`.
Invalid values raise an `ArgumentError` that names the component, attribute,
expected type or enum, and received value—for example,
`ui_button :disabled must be a boolean; got: "yes"`.

Each builder's ExDoc entry includes a schema-derived option table showing types,
required attributes and events, enum values, and defaults. The corresponding
named option type—for example `t:GPUI.UI.slider_options/0` or
`t:GPUI.UI.Overlay.dialog_options/0`—provides the same contract to editors,
Dialyzer, and library consumers. Both projections come from the shared internal
component schema, so native decoding, validation, types, and documentation
cannot drift into separate option registries.
