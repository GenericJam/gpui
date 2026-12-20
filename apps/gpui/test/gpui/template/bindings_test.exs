defmodule GPUI.Template.BindingsTest do
  use ExUnit.Case, async: true

  defmodule Toolbar do
    import GPUI.Template, only: [sigil_GPUI: 2]

    def bar(assigns) do
      ~GPUI"""
      <div>
        <button id="tool-save" phx-click="tool_save">Save</button>
        {assigns.children}
      </div>
      """
    end

    def panel(assigns) do
      actions = for action <- Map.get(assigns, :action, []), do: action.children
      ~GPUI"<div>{actions}</div>"
    end

    # Never called as a component by `Screens`: not one of its bindings.
    def other(_assigns), do: ~GPUI|<button phx-click="tool_other">Other</button>|
  end

  defmodule Screens do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div>
        <button id="save" phx-click="save">Save</button>
        <text_input id="name" value={assigns.name} phx-change="named" phx-submit="save" />
        <button :if={assigns.admin} id="purge" phx-click="purge">Purge</button>
        <button :else id="request" phx-click="request_admin">Ask</button>
        <button :for={id <- assigns.ids} id={"row-#{id}"} phx-click={"select:#{id}"}>Row</button>
        <template :for={id <- assigns.ids}><div phx-click="row_menu">{id}</div></template>
        <Toolbar.bar phx-click="bar_clicked"><text>Bar</text></Toolbar.bar>
        <Toolbar.panel>
          <:action phx-click="slot_action">Go</:action>
        </Toolbar.panel>
        <.footer />
        {if assigns.admin, do: ~GPUI(<button phx-click="nested">Nested</button>)}
      </div>
      """
    end

    def footer(_assigns), do: ~GPUI|<button id="help" phx-click="help">Help</button>|
  end

  defmodule Plain do
    def answer, do: 42
  end

  # A component function named `all`, next to one no template calls.
  defmodule Kit do
    import GPUI.Template, only: [sigil_GPUI: 2]

    def all(_assigns), do: ~GPUI|<button phx-click="kit_all">All</button>|
    def unused(_assigns), do: ~GPUI|<button phx-click="kit_unused">Unused</button>|
  end

  defmodule KitView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns), do: ~GPUI|<div><Kit.all /></div>|
  end

  test "lists the events a module's templates and the components they call bind by name" do
    bindings = GPUI.Template.bindings(Screens)
    here = Path.relative_to_cwd(__ENV__.file)

    # Everything this file binds by name, in source order: branches that may never render,
    # component tags and slot entries, nested templates and called components included.
    assert for(b <- bindings, do: {b.line, b.attr, b.event, b.tag}) == [
             {10, "phx-click", "tool_save", "button"},
             {32, "phx-click", "save", "button"},
             {33, "phx-change", "named", "text_input"},
             {33, "phx-submit", "save", "text_input"},
             {34, "phx-click", "purge", "button"},
             {35, "phx-click", "request_admin", "button"},
             {37, "phx-click", "row_menu", "div"},
             {38, "phx-click", "bar_clicked", "Toolbar.bar"},
             {40, "phx-click", "slot_action", "action"},
             {43, "phx-click", "nested", "button"},
             {48, "phx-click", "help", "button"}
           ]

    assert Enum.all?(bindings, &(&1.file == here))
    # A name built in braces is known only once rendered.
    refute Enum.any?(bindings, &String.starts_with?(&1.event, "select"))
    # `Toolbar.other/1` is never called as a component.
    refute Enum.any?(bindings, &(&1.event == "tool_other"))
  end

  test "a component module lists its own bindings, in any of its functions" do
    assert ~w(tool_save tool_other) == for(b <- GPUI.Template.bindings(Toolbar), do: b.event)
  end

  test "a called component reaches its own function only, whatever its name" do
    assert for(b <- GPUI.Template.bindings(KitView), do: b.event) == ["kit_all"]
  end

  test "a module without templates, or not loaded, binds nothing" do
    assert GPUI.Template.bindings(Plain) == []
    assert GPUI.Template.bindings(:no_such_module_anywhere) == []
  end
end
