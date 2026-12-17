defmodule GPUI.Test.Native.KeyboardFocusTest do
  use GPUI.Test, native: [size: {480, 200}]

  defmodule FormView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2">
        <GPUI.UI.input
          id="name"
          label="Name"
          value={assigns.value}
          phx-change="name_changed"
          phx-focus="name_focused"
          phx-blur="name_blurred"
        />
        <div class="flex gap-2">
          <button id="scan" phx-click="scan" phx-focus="focused" accessibility_label="Scan">Scan</button>
          <button id="save" phx-click="save" phx-focus="focused" accessibility_label="Save">Save</button>
        </div>
      </div>
      """
    end
  end

  test "Tab and Shift+Tab move focus through the input and buttons in order", %{ui: ui} do
    render(ui, FormView, value: "Ada")
    settle(ui)

    press(ui, :tab)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :focus, event: "name_focused", value: %{id: "name"}}}}

    press(ui, :tab)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :blur, event: "name_blurred", value: %{id: "name"}}}}

    assert_receive {:gpui, ^ui, {:event, %{type: :focus, event: "focused", value: %{id: "scan"}}}}

    press(ui, :tab)
    assert_receive {:gpui, ^ui, {:event, %{type: :focus, event: "focused", value: %{id: "save"}}}}

    press(ui, :enter)
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "save"}}}

    press(ui, "shift-tab")
    assert_receive {:gpui, ^ui, {:event, %{type: :focus, event: "focused", value: %{id: "scan"}}}}

    press(ui, :space)
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "scan"}}}
  end

  test "Shift+Tab with nothing focused reaches the last tab stop", %{ui: ui} do
    render(ui, FormView, value: "Ada")
    settle(ui)

    press(ui, "shift-tab")
    assert_receive {:gpui, ^ui, {:event, %{type: :focus, event: "focused", value: %{id: "save"}}}}
    refute_received {:gpui, ^ui, {:event, %{type: :focus, event: "name_focused"}}}
  end
end
