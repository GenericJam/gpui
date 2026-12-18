# Templates and elements


`GPUI.UI` provides controlled Elixir components backed directly by
`gpui-component`. Components build ordinary `%GPUI.Element{}` data; the native
display owns GPUI entities, callbacks, focus, and transient interaction state.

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

`:if` and `:for` work as in HEEx, on elements, components and slot entries:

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
- `:key={expr}`, with `:for`, gives each repeated element its `id` (converted with
  `to_string/1`). Native controls are matched across renders by id, so keyed items keep
  their state (focus, scroll position, an open list) when the list reorders or when
  unrelated assigns change.

They build the same elements as a `for`, or an `if ... else: []`, spliced in with
`{...}`: on a template's root element, `:for` makes the template a list and a false `:if`
makes it `[]`, which a parent template splices in like any other. Misuse is a
compile error: `:for` without a generator or with several, `:key` without `:for`,
`:key` together with `id`, `:key` on a slot entry, a directive given a string instead
of `{expr}`, a repeated directive, and any other `:`-attribute.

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
