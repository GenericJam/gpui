defmodule GPUI.Test.Native.SelectTest do
  use GPUI.Test, native: [size: {480, 320}]

  defmodule SelectView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex p-4">
        <div class="w-[120px]">
          <GPUI.UI.select
            id="kind"
            label="Kind"
            value={assigns.value}
            options={[%{value: "short", label: "Short"}, %{value: "long", label: "A much longer option label"}]}
            menu_width={assigns.menu_width}
            phx-change="kind_changed"
          />
        </div>
      </div>
      """
    end
  end

  defmodule ScanView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex p-4">
        <div class="w-[200px]">
          <GPUI.UI.select
            id="scan-with"
            label="Scan with"
            value={assigns.value}
            options={[
              %{label: "Phone", value: "phone"},
              %{label: "Scanner (none yet)", value: "scanner", disabled: true},
              %{label: "Webcam", value: "webcam"},
              %{label: "Set up a device…", value: "setup"}
            ]}
            phx-change="scan_with"
          />
        </div>
      </div>
      """
    end
  end

  test "a choice the view refuses goes back to the view's value", %{ui: ui} do
    render(ui, ScanView, value: "phone")
    settle(ui)

    click(ui, "scan-with")
    settle(ui)
    press(ui, :arrow_down)
    press(ui, :arrow_down)
    press(ui, :enter)
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "scan_with", value: "setup"}}}

    # The view performs the action and keeps its value.
    render(ui, ScanView, value: "phone")
    settle(ui)
    assert %{role: "combobox", value: "Phone"} = accessible(ui, "scan-with")
  end

  test "the arrow keys pass over a disabled option and a click doesn't choose it", %{ui: ui} do
    render(ui, ScanView, value: "phone")
    settle(ui)

    click(ui, "scan-with")
    settle(ui)
    press(ui, :arrow_down)
    press(ui, :enter)
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "scan_with", value: "webcam"}}}

    render(ui, ScanView, value: "phone")
    settle(ui)
    %{x: x, y: y, width: width, height: height} = bounds(ui, "scan-with")
    # The list opens 11 points below the box, with rows 28 points high.
    row = fn n -> {x + width / 2, y + height + 11 + 28 * (n - 0.5)} end
    click(ui, "scan-with")
    settle(ui)
    # The second row of the open list, the disabled scanner, takes no click; the list
    # stays open and its third row, the webcam, takes one.
    click(ui, row.(2))
    settle(ui)
    refute_receive {:gpui, ^ui, {:event, %{type: :change, event: "scan_with"}}}, 300
    assert %{value: "Phone"} = accessible(ui, "scan-with")
    click(ui, row.(3))
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "scan_with", value: "webcam"}}}
  end

  # Opens the list, then clicks on its first option, `past` points to the right of the
  # select's box: only a list wider than the box is there to take the click.
  defp pick_beyond_the_box(ui, past) do
    %{x: x, y: y, width: width, height: height} = bounds(ui, "kind")
    click(ui, "kind")
    settle(ui)
    click(ui, {x + width + past, y + height + 22})
    settle(ui)
  end

  test "menu_width opens a list wider than its box", %{ui: ui} do
    render(ui, SelectView, value: nil, menu_width: 280)
    settle(ui)

    pick_beyond_the_box(ui, 60)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "kind_changed", value: "short"}}}
  end

  test "without menu_width the list is the box's width", %{ui: ui} do
    render(ui, SelectView, value: nil, menu_width: 0)
    settle(ui)

    pick_beyond_the_box(ui, 60)
    refute_receive {:gpui, ^ui, {:event, %{type: :change, event: "kind_changed"}}}, 300
  end
end
