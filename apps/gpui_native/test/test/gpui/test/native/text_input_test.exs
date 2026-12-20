defmodule GPUI.Test.Native.TextInputTest do
  use GPUI.Test, native: [size: {400, 240}]

  defmodule BannerView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2 p-4">
        <div :if={assigns.banner} id="banner" class="h-[24px]"><text>Saved</text></div>
        <text_input id="title" class="w-[240px] h-[32px]" value={assigns.title} phx-change="titled" />
      </div>
      """
    end
  end

  # Element numbers shift when a node appears above the input; one keyed by them would be
  # replaced and drop the keyboard.
  test "a text input keeps its focus and edits when the tree above it changes", %{ui: ui} do
    render(ui, BannerView, banner: false, title: "")
    settle(ui)
    focus(ui, "title")
    type(ui, "a")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "titled", value: "a"}}}

    render(ui, BannerView, banner: true, title: "a")
    settle(ui)
    type(ui, "b")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "titled", value: "ab"}}}
  end

  defmodule AlignedView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2 p-4">
        <text_input id="amount" class={"w-[240px] h-[32px] " <> assigns.align}
          value={assigns.value} phx-change="changed" />
      </div>
      """
    end
  end

  # The caret goes where the pointer is on the text as drawn: on a right-aligned value,
  # left of it.
  test "a click places the caret on right-aligned text as drawn", %{ui: ui} do
    render(ui, AlignedView, align: "text-right", value: "ab")
    settle(ui)
    click(ui, "amount")
    type(ui, "x")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "changed", value: "xab"}}}
  end

  test "a click past left-aligned text puts the caret at its end", %{ui: ui} do
    render(ui, AlignedView, align: "text-left", value: "ab")
    settle(ui)
    click(ui, "amount")
    type(ui, "x")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "changed", value: "abx"}}}
  end

  test "Cmd-Left and Cmd-Right move to the line's start and end, with Shift selecting",
       %{ui: ui} do
    render(ui, AlignedView, align: "text-left", value: "ab")
    settle(ui)
    focus(ui, "amount")

    press(ui, "cmd-left")
    type(ui, "x")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "changed", value: "xab"}}}
    render(ui, AlignedView, align: "text-left", value: "xab")

    press(ui, "cmd-shift-right")
    type(ui, "y")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "changed", value: "xy"}}}
    render(ui, AlignedView, align: "text-left", value: "xy")

    press(ui, "cmd-right")
    press(ui, "shift-home")
    type(ui, "z")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "changed", value: "z"}}}
  end

  defmodule AccessibleFieldsView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2 p-4">
        <GPUI.UI.input id="name" label="Display name" value={assigns.name} phx-change="name" />
        <GPUI.UI.input
          id="notes"
          label="Notes"
          value={assigns.notes}
          multiline={true}
          phx-change="notes"
        />
        <GPUI.UI.input id="secret" label="Password" value={assigns.secret} masked={true} phx-change="secret" />
      </div>
      """
    end
  end

  test "text inputs expose TextRun children in the AccessKit tree while masked inputs do not",
       %{ui: ui} do
    render(ui, AccessibleFieldsView, name: "Ada", notes: "line 1\nline 2", secret: "hunter2")
    settle(ui)

    focus(ui, "name")
    settle(ui)

    assert %{
             role: "textbox",
             name: "Display name",
             value: "Ada",
             focused: true,
             children: [%{role: "text", name: "Ada"}]
           } = accessible(ui, "name")

    assert %{
             role: "textbox",
             name: "Notes",
             multiline: true,
             value: "line 1\nline 2",
             children: [%{role: "text", name: "line 1\n"}, %{role: "text", name: "line 2"}]
           } = accessible(ui, "notes")

    secret = accessible(ui, "secret")
    assert secret.role == "passwordinput"
    assert secret.name == "Password"
    refute Map.has_key?(secret, :value)
    # The only child is the mask-toggle button: no TextRun or secret text is exposed.
    assert [%{role: "button"}] = secret.children
  end
end
