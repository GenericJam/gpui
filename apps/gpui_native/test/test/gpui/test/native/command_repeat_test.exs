defmodule GPUI.Test.Native.CommandRepeatTest do
  use GPUI.Test,
    native: [
      size: {480, 200},
      commands: [
        GPUI.Command.new("scan", "space"),
        GPUI.Command.new("save", "enter", priority: :window),
        GPUI.Command.new("next_page", "right"),
        GPUI.Command.new("previous_page", "left", repeat: false),
        GPUI.Command.new("zoom", "z", repeat: true)
      ]
    ]

  defmodule ToolbarView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex gap-2">
        <button id="retry" phx-click="retry" accessibility_label="Retry">Retry</button>
        <div id="empty" class="w-[200px] h-[60px]"></div>
      </div>
      """
    end
  end

  setup %{ui: ui} do
    render(ui, ToolbarView, %{})
    settle(ui)
    :ok
  end

  test "a held Space or Enter runs its command once per press", %{ui: ui} do
    press(ui, :space, repeat: 5)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "scan"} = scan}}
    refute Map.has_key?(scan, :value)
    refute_receive {:gpui, ^ui, {:event, %{type: :command, event: "scan"}}}, 100

    press(ui, :enter, repeat: 5)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "save"}}}
    refute_receive {:gpui, ^ui, {:event, %{type: :command, event: "save"}}}, 100

    # The next press runs it again.
    press(ui, :space)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "scan"}}}
  end

  test "repeat: false makes any key's command once per press", %{ui: ui} do
    press(ui, :arrow_left, repeat: 3)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "previous_page"}}}
    refute_receive {:gpui, ^ui, {:event, %{type: :command, event: "previous_page"}}}, 100
  end

  test "a repeating command runs for each repeat, which says repeat: true", %{ui: ui} do
    press(ui, :arrow_right, repeat: 2)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "next_page"} = first}}
    refute Map.has_key?(first, :value)

    for _repeat <- 1..2 do
      assert_receive {:gpui, ^ui,
                      {:event, %{type: :command, event: "next_page", value: %{repeat: true}}}}
    end

    refute_receive {:gpui, ^ui, {:event, %{type: :command, event: "next_page"}}}, 100

    press(ui, "z", repeat: 1)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "zoom"} = zoom}}
    refute Map.has_key?(zoom, :value)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :command, event: "zoom", value: %{repeat: true}}}}
  end

  test "a held window-priority key stays the command's: the focused button gets none of it",
       %{ui: ui} do
    press(ui, :tab)
    assert %{id: "retry"} = accessible(ui, :focused)

    press(ui, :enter, repeat: 4)
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "save"}}}
    refute_receive {:gpui, ^ui, {:event, %{type: :command, event: "save"}}}, 100
    refute_received {:gpui, ^ui, {:event, %{type: :click, event: "retry"}}}
  end
end
