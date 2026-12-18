defmodule GPUI.Test.Native.ButtonStyleTest do
  use GPUI.Test, native: [size: {360, 120}]

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex items-start gap-2 p-2">
        <button id="plain" phx-click="plain">Documents</button>
        <button id="tight" class="px-1 py-0 rounded-none cursor-default" phx-click="tight">Documents</button>
        <button id="wide" class="px-[20px]" phx-click="wide">Documents</button>
      </div>
      """
    end
  end

  test "a button's own padding classes win over its defaults; a plain button keeps them",
       %{ui: ui} do
    render(ui, View, %{})

    plain = bounds(ui, "plain")
    tight = bounds(ui, "tight")
    wide = bounds(ui, "wide")

    # The same label in each: the sizes differ by the padding alone. Plain: 10 px across,
    # 6 px down; `px-1 py-0`: 4 px and none; `px-[20px]`: 20 px across, the default 6 down.
    assert_in_delta plain.width - tight.width, 2 * (10 - 4), 0.01
    assert_in_delta plain.height - tight.height, 2 * 6, 0.01
    assert_in_delta wide.width - plain.width, 2 * (20 - 10), 0.01
    assert_in_delta wide.height, plain.height, 0.01

    # Still a real button: named by its text and pressed by a click.
    assert %{role: "button", name: "Documents"} = accessible(ui, "tight")
    click(ui, "tight")
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "tight"}}}
  end
end
