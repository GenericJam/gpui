defmodule GPUI.Test.Native.MultilineInputTest do
  use GPUI.Test, native: [size: {360, 320}]

  @long "Gestion immobilière Lefèvre et fils renouvellement — December 2026"

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col p-2">
        <div id="name-box" class="flex w-[320px]">
          <GPUI.UI.input
            id="name"
            label="Name"
            value={assigns.value}
            placeholder="Document name"
            multiline={true}
            max_lines={4}
            submit_policy={assigns.policy}
            focus_request={1}
            phx-change="name_changed"
            phx-submit="name_submitted"
            phx-focus="name_focused"
            phx-blur="name_blurred"
          />
        </div>
        <button id="other" phx-click="other">Other</button>
      </div>
      """
    end
  end

  defp render_name(ui, value, policy \\ "submit"),
    do: render(ui, View, value: value, policy: policy)

  test "a long value wraps, grows the field up to max_lines and stays editable", %{ui: ui} do
    render_name(ui, "")
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{type: :focus, event: "name_focused"}}}
    one_line = bounds(ui, "name-box").height

    type(ui, @long)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "name_changed", value: @long}}}

    # The value comes back from the view; the field wraps it onto more lines.
    render_name(ui, @long)
    settle(ui)
    grown = bounds(ui, "name-box").height
    assert grown > one_line * 1.5

    # Past max_lines it stops growing and scrolls inside.
    long = String.duplicate(@long <> " ", 6)
    render_name(ui, long)
    settle(ui)
    capped = bounds(ui, "name-box").height
    assert capped > grown
    longer = long <> long
    render_name(ui, longer)
    settle(ui)
    assert_in_delta bounds(ui, "name-box").height, capped, 0.5

    # A screen reader hears a multi-line text field and its whole value.
    assert %{role: "textbox", name: "Name", multiline: true, value: ^longer} =
             accessible(ui, "name")

    click(ui, "other")
    assert_receive {:gpui, ^ui, {:event, %{type: :blur, event: "name_blurred"}}}
  end

  test "Enter submits and Shift+Enter inserts a newline; \"newline\" makes Enter one",
       %{ui: ui} do
    render_name(ui, "")
    settle(ui)
    type(ui, "Invoice")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Invoice"}}}
    render_name(ui, "Invoice")

    press(ui, "shift-enter")

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "name_changed", value: "Invoice\n"}}}

    refute_received {:gpui, ^ui, {:event, %{type: :submit}}}

    render_name(ui, "Invoice\n")
    type(ui, "7")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Invoice\n7"}}}
    render_name(ui, "Invoice\n7")
    press(ui, :enter)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :submit, event: "name_submitted", value: "Invoice\n7"}}}

    refute_received {:gpui, ^ui, {:event, %{type: :change, value: "Invoice\n7\n"}}}

    render_name(ui, "Invoice\n7", "newline")
    settle(ui)
    focus(ui, "name")
    press(ui, :enter)

    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: value}}}
                   when byte_size(value) > byte_size("Invoice\n7")

    assert value |> String.graphemes() |> Enum.count(&(&1 == "\n")) == 2
    refute_received {:gpui, ^ui, {:event, %{type: :submit}}}
  end
end
