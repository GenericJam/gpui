defmodule GPUI.Test.Native.TooltipTest do
  use GPUI.Test, native: [size: {360, 220}]

  @full "Taxes and other documents"

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col items-start gap-4 p-4">
        <button id="place" class="w-[90px]" title="Save to Taxes and other documents" phx-click="pick">
          <div class="truncate">Taxes and other documents</div>
        </button>
        <div id="note" class="w-[120px]" title="A note">Note</div>
        <button id="other" phx-click="other">Other</button>
      </div>
      """
    end
  end

  defp tooltip(ui), do: accessible(ui, role: :tooltip)

  test "resting the pointer shows the title after the delay; leaving and Escape hide it",
       %{ui: ui} do
    render(ui, View, %{})

    hover(ui, "place")
    advance(ui, 499)
    refute tooltip(ui)
    advance(ui, 1)
    assert %{name: "Save to Taxes and other documents"} = tooltip(ui)

    hover(ui, "other")
    refute tooltip(ui)

    # Escape hides it until the pointer has left and come back.
    hover(ui, "place")
    advance(ui, 500)
    assert tooltip(ui)
    press(ui, :escape)
    refute tooltip(ui)
    advance(ui, 500)
    refute tooltip(ui)

    hover(ui, "other")
    hover(ui, "note")
    advance(ui, 500)
    assert %{name: "A note"} = tooltip(ui)
  end

  test "coming back restarts the delay: an earlier wait never shows it early", %{ui: ui} do
    render(ui, View, %{})

    hover(ui, "place")
    advance(ui, 300)
    hover(ui, "other")
    hover(ui, "place")

    # The first wait would have ended here, 500 ms after the first hover.
    advance(ui, 200)
    refute tooltip(ui)
    advance(ui, 299)
    refute tooltip(ui)
    advance(ui, 1)
    assert %{name: "Save to Taxes and other documents"} = tooltip(ui)
  end

  test "keyboard focus shows the title after the delay; moving focus away hides it",
       %{ui: ui} do
    render(ui, View, %{})

    focus(ui, "place")
    advance(ui, 499)
    refute tooltip(ui)
    advance(ui, 1)
    assert %{name: "Save to Taxes and other documents"} = tooltip(ui)

    focus(ui, "other")
    refute tooltip(ui)
  end

  test "a truncated label still names its button in full; the title describes it", %{ui: ui} do
    render(ui, View, %{})

    assert %{role: "button", name: @full, description: "Save to Taxes and other documents"} =
             accessible(ui, "place")
  end
end

defmodule GPUI.Test.Native.TooltipEscapeTest do
  use GPUI.Test,
    native: [size: {360, 160}, commands: [GPUI.Command.new("close_panel", "escape")]]

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col items-start gap-4 p-4">
        <button id="place" title="Save to Documents" phx-click="pick">Place</button>
      </div>
      """
    end
  end

  test "one Esc hides a showing tooltip and does nothing else; the next runs the shortcut",
       %{ui: ui} do
    render(ui, View, %{})
    focus(ui, "place")
    advance(ui, 500)
    assert accessible(ui, role: :tooltip)

    press(ui, :escape)
    refute accessible(ui, role: :tooltip)
    assert %{id: "place"} = accessible(ui, :focused)
    refute_received {:gpui, ^ui, {:event, %{type: :command, event: "close_panel"}}}

    # The window's Esc shortcut handles the next one: the focus stays.
    press(ui, :escape)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "close_panel"}}}
    assert %{id: "place"} = accessible(ui, :focused)
  end
end
