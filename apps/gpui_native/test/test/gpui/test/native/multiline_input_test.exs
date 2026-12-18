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
            max_lines={Map.get(assigns, :max_lines, 4)}
            submit_policy={assigns.policy}
            newlines={Map.get(assigns, :newlines, true)}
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

  defp undo_key, do: if(match?({:unix, :darwin}, :os.type()), do: "cmd-z", else: "ctrl-z")

  test "newlines={false}: Shift+Enter submits like Enter instead of breaking the line",
       %{ui: ui} do
    render(ui, View, value: "", policy: "submit", newlines: false)
    settle(ui)
    type(ui, "Rent")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Rent"}}}
    render(ui, View, value: "Rent", policy: "submit", newlines: false)

    press(ui, "shift-enter")

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :submit, event: "name_submitted", value: "Rent"}}}

    press(ui, :enter)
    assert_receive {:gpui, ^ui, {:event, %{type: :submit, value: "Rent"}}}
    refute_received {:gpui, ^ui, {:event, %{type: :blur}}}
    assert %{value: "Rent", multiline: true, focused: true} = accessible(ui, "name")
  end

  # The component as a display gets it, past `UI.input`'s check refusing this combination.
  defmodule RawView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      input =
        GPUI.UI.input(%{
          id: "name",
          label: "Name",
          value: assigns.value,
          multiline: true,
          newlines: false,
          focus_request: 1,
          "phx-change": "name_changed",
          "phx-submit": "name_submitted"
        })

      %{input | attrs: Keyword.put(input.attrs, :submit_policy, "newline")}
    end
  end

  test "a field without line breaks submits on Enter even with the newline policy", %{ui: ui} do
    render(ui, RawView, value: "Rent")
    settle(ui)
    press(ui, :enter)
    assert_receive {:gpui, ^ui, {:event, %{type: :submit, value: "Rent"}}}
    refute_received {:gpui, ^ui, {:event, %{type: :change}}}
    assert %{value: "Rent"} = accessible(ui, "name")
  end

  test "changing the field's lines while it has the focus keeps it, unreported", %{ui: ui} do
    render_name(ui, "")
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{type: :focus, event: "name_focused"}}}
    type(ui, "Rent")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Rent"}}}
    press(ui, :enter)
    assert_receive {:gpui, ^ui, {:event, %{type: :submit, value: "Rent"}}}

    render(ui, View, value: "Rent", policy: "submit", max_lines: 3)
    settle(ui)
    refute_received {:gpui, ^ui, {:event, %{type: :blur}}}
    refute_received {:gpui, ^ui, {:event, %{type: :focus}}}
    assert %{focused: true} = accessible(ui, "name")

    click(ui, "other")
    assert_receive {:gpui, ^ui, {:event, %{type: :blur, event: "name_blurred"}}}
  end

  test "the field shows the value the view answers an edit with", %{ui: ui} do
    render_name(ui, "")
    settle(ui)
    type(ui, "X")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "X"}}}
    render_name(ui, "X")

    press(ui, "shift-enter")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "X\n"}}}

    # The view takes no line breaks: it answers the edit with the value it had.
    render_name(ui, "X")
    assert %{value: "X"} = accessible(ui, "name")

    type(ui, "Y")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "XY"}}}
  end

  test "a controlled update while typing keeps the caret and the undo history", %{ui: ui} do
    render_name(ui, "")
    settle(ui)
    type(ui, "Hydro bill")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Hydro bill"}}}
    render_name(ui, "Hydro bill")

    press(ui, "shift-enter")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Hydro bill\n"}}}
    # The view turns the line break into a space; typing goes on after it.
    render_name(ui, "Hydro bill ")
    type(ui, "kitchen")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "Hydro bill kitchen"}}}
    render_name(ui, "Hydro bill kitchen")

    # A caret inside the text stays where it was when the view rewrites the value.
    press(ui, "left")
    press(ui, "left")
    render_name(ui, "HYDRO BILL KITCHEN")
    type(ui, "_")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: "HYDRO BILL KITCH_EN"}}}
    render_name(ui, "HYDRO BILL KITCH_EN")

    # The rewrite is undoable like the typing around it.
    press(ui, undo_key())
    assert_receive {:gpui, ^ui, {:event, %{type: :change, value: undone}}}
    assert undone != "HYDRO BILL KITCH_EN"
  end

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
