defmodule GPUI.Test.Native.SegmentedRadioTest do
  use GPUI.Test, native: [size: {480, 160}]

  # A segmented control: styled buttons with the radio role inside a group.
  defmodule FormatView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-3 p-2">
        <button id="before" phx-click="before">Before</button>
        <div id="format" class="flex gap-1" accessibility_role="group" accessibility_label="Format">
          <button id="format-pdf" class="px-3 h-[28px] rounded-[8px]" accessibility_role="radio" accessibility_checked={assigns.format == "pdf"} phx-click="format:pdf">PDF</button>
          <button id="format-png" class="px-3 h-[28px] rounded-[8px]" accessibility_role="radio" accessibility_checked={assigns.format == "png"} accessibility_disabled={assigns.png_disabled} phx-click="format:png">PNG</button>
          <button id="format-jpg" class="px-3 h-[28px] rounded-[8px]" accessibility_role="radio" accessibility_checked={assigns.format == "jpg"} phx-click="format:jpg">JPEG</button>
        </div>
        <button id="after" phx-click="after">After</button>
      </div>
      """
    end
  end

  defp render_format(ui, opts) do
    render(ui, FormatView, Keyword.merge([format: "pdf", png_disabled: false], opts))
    settle(ui)
  end

  test "the radios of a group are one Tab stop, at the checked one", %{ui: ui} do
    render_format(ui, format: "png")
    assert %{role: "radio", name: "PNG", checked: true} = accessible(ui, "format-png")

    focus(ui, "before")
    press(ui, :tab)
    assert %{id: "format-png"} = accessible(ui, :focused)
    press(ui, :tab)
    assert %{id: "after"} = accessible(ui, :focused)
    press(ui, "shift-tab")
    assert %{id: "format-png"} = accessible(ui, :focused)
    press(ui, "shift-tab")
    assert %{id: "before"} = accessible(ui, :focused)

    # The checked radio is disabled: the first enabled one is the group's stop.
    render_format(ui, format: "png", png_disabled: true)
    focus(ui, "before")
    press(ui, :tab)
    assert %{id: "format-pdf"} = accessible(ui, :focused)
  end

  test "arrow keys click the next enabled radio and the focus follows the check", %{ui: ui} do
    render_format(ui, format: "pdf", png_disabled: true)
    focus(ui, "format-pdf")

    press(ui, :arrow_right)
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "format:jpg"}}}
    render_format(ui, format: "jpg", png_disabled: true)
    assert %{id: "format-jpg", checked: true} = accessible(ui, :focused)

    press(ui, :arrow_down)
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "format:pdf"}}}
    render_format(ui, format: "pdf", png_disabled: true)
    assert %{id: "format-pdf"} = accessible(ui, :focused)

    press(ui, :arrow_left)
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "format:jpg"}}}

    # The app turns the click down: the check and the focus stay where they were.
    render_format(ui, format: "pdf", png_disabled: true)
    assert %{id: "format-pdf"} = accessible(ui, :focused)

    # Space still clicks the focused radio.
    press(ui, :space)
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "format:pdf"}}}
  end
end
