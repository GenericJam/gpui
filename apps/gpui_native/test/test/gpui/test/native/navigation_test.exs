defmodule GPUI.Test.Native.NavigationTest do
  use GPUI.Test, native: [size: {360, 220}]

  defmodule TabsView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <GPUI.UI.tabs
        id="settings-tabs"
        value={assigns.section}
        options={assigns.options}
        disabled={assigns.disabled}
        variant="segmented"
        phx-change="section_changed"
      />
      """
    end
  end

  defmodule DialogView do
    use GPUI.View

    alias GPUI.UI.Overlay

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <Overlay.dialog
        id="settings-dialog"
        open={assigns.open}
        title="Settings"
        width={280}
        phx-change="dialog_changed"
      >
        <:trigger>
          <button id="dialog-trigger"><text>Open settings</text></button>
        </:trigger>
        <:content>
          <button id="dialog-action" phx-click="dialog_action"><text>Apply</text></button>
        </:content>
      </Overlay.dialog>
      """
    end
  end

  defmodule AccordionView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <GPUI.UI.accordion
        id="settings-sections"
        expanded={assigns.expanded}
        multiple={true}
        disabled={assigns.disabled}
        phx-change="sections_changed"
      >
        <GPUI.UI.accordion_item id="account" title="Account">
          <text>Account settings</text>
        </GPUI.UI.accordion_item>
        <GPUI.UI.accordion_item id="security" title="Security">
          <text>Security settings</text>
        </GPUI.UI.accordion_item>
      </GPUI.UI.accordion>
      """
    end
  end

  defp render_tabs(ui, opts \\ []) do
    defaults = [
      section: "general",
      disabled: false,
      options: [
        %{label: "General", value: "general"},
        %{label: "Advanced", value: "advanced"},
        %{label: "Audit", value: "audit"}
      ]
    ]

    render(ui, TabsView, Keyword.merge(defaults, opts))
  end

  defp render_accordion(ui, opts \\ []) do
    defaults = [expanded: [], disabled: false]
    render(ui, AccordionView, Keyword.merge(defaults, opts))
    settle(ui)
  end

  test "dialog trigger has stable bounds and requests a controlled open state", %{ui: ui} do
    render(ui, DialogView, open: false)
    settle(ui)

    assert %{width: width, height: height} = bounds(ui, "settings-dialog")
    assert width > 0
    assert height > 0

    focus(ui, "settings-dialog")
    press(ui, :enter)

    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "dialog_changed", value: true}}}
  end

  test "dialog opens in the native top layer and routes content activation", %{ui: ui} do
    render(ui, DialogView, open: true)
    settle(ui)

    assert %{width: width, height: height} = bounds(ui, "dialog-action")
    assert width > 0
    assert height > 0

    click(ui, "dialog-action")
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "dialog_action"}}}
  end

  test "dialog routes Escape closure and restores its trigger focus", %{ui: ui} do
    render(ui, DialogView, open: false)
    focus(ui, "settings-dialog")
    press(ui, :enter)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "dialog_changed", value: true}}}

    render(ui, DialogView, open: true)
    settle(ui)
    press(ui, :escape)

    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "dialog_changed", value: false}}}

    render(ui, DialogView, open: false)
    press(ui, :enter)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "dialog_changed", value: true}}}
  end

  defmodule PaletteView do
    use GPUI.View

    alias GPUI.UI.Overlay

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2">
        <GPUI.UI.input id="first" label="First" value="" focus_request={1}
          phx-change="first_changed" />
        <GPUI.UI.input id="second" label="Second" value="" focus_request={assigns.focus}
          phx-change="second_changed" />
        <Overlay.dialog id="palette" open={assigns.open} title="Palette" width={240}
          phx-change="palette_changed">
          <:content>
            <GPUI.UI.input id="query" label="Query" value={assigns.query} focus_request={1}
              phx-change="query_changed" phx-submit="query_submitted" />
          </:content>
        </Overlay.dialog>
      </div>
      """
    end
  end

  # The app owns a dialog's open state; Enter in its content belongs to the content.
  test "Enter in a dialog's input submits once and leaves the dialog open", %{ui: ui} do
    render(ui, PaletteView, open: true, focus: 0, query: "")
    settle(ui)
    type(ui, "q")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "query_changed", value: "q"}}}
    render(ui, PaletteView, open: true, focus: 0, query: "q")
    press(ui, :enter)

    assert_receive {:gpui, ^ui, {:event, %{type: :submit, event: "query_submitted"}}}
    refute_receive {:gpui, ^ui, {:event, %{type: :submit, event: "query_submitted"}}}
    refute_received {:gpui, ^ui, {:event, %{event: "palette_changed"}}}

    # Still open, and the input still has the keyboard.
    type(ui, "r")
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "query_changed", value: "qr"}}}
  end

  # A command picked in a palette can ask for focus as the palette closes; the dialog
  # returning focus to where it opened from must not undo that.
  test "focus asked for while a dialog closes stays there", %{ui: ui} do
    render(ui, PaletteView, open: false, focus: 0, query: "")
    settle(ui)
    render(ui, PaletteView, open: true, focus: 0, query: "")
    settle(ui)

    render(ui, PaletteView, open: false, focus: 1, query: "")
    settle(ui)
    type(ui, "x")

    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "second_changed", value: "x"}}}
    refute_received {:gpui, ^ui, {:event, %{event: "first_changed"}}}
  end

  test "accordion items expose stable targets and controlled pointer changes", %{ui: ui} do
    render_accordion(ui)

    assert %{width: width, height: height} = bounds(ui, "settings-sections")
    assert width > 0
    assert height > 0
    assert %{height: item_height} = bounds(ui, "account")
    assert item_height > 0

    click(ui, "account")

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "sections_changed", value: ["account"]}}}

    render_accordion(ui, expanded: ["account"])
    click(ui, "security")

    assert_receive {:gpui, ^ui,
                    {:event,
                     %{
                       type: :change,
                       event: "sections_changed",
                       value: ["account", "security"]
                     }}}
  end

  test "disabled accordion groups suppress pointer changes", %{ui: ui} do
    render_accordion(ui, disabled: true)
    click(ui, "account")
    refute_receive {:gpui, ^ui, {:event, _event}}
  end

  test "tabs expose stable bounds and deterministic keyboard navigation", %{ui: ui} do
    render_tabs(ui)

    assert %{width: width, height: height} = bounds(ui, "settings-tabs")
    assert width > 0
    assert height > 0

    focus(ui, "settings-tabs")
    press(ui, :arrow_right)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "section_changed", value: "advanced"}}}

    render_tabs(ui, section: "advanced")
    focus(ui, "settings-tabs")
    press(ui, :arrow_left)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "section_changed", value: "general"}}}
  end

  test "disabled tabs do not emit keyboard changes", %{ui: ui} do
    render_tabs(ui, disabled: true)
    focus(ui, "settings-tabs")
    press(ui, :arrow_right)
    refute_receive {:gpui, ^ui, {:event, _event}}
  end
end

defmodule GPUI.Test.Native.DialogEnterTest do
  use GPUI.Test,
    native: [
      size: {480, 320},
      commands: [GPUI.Command.new("page_enter", "enter"), GPUI.Command.new("rename", "f2")]
    ]

  defmodule TrashView do
    use GPUI.View

    alias GPUI.UI
    alias GPUI.UI.Overlay

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <text>Files</text>
        <button id="page" phx-click="page_pressed" accessibility_label="Page">Page</button>
        <Overlay.dialog id="trash" open={assigns.open} title="Trash" width={320}
          phx-change="trash_changed" phx-confirm={assigns.confirm}>
          <:content>
            <UI.input id="reason" label="Reason" value="" phx-change="reason_changed" phx-submit="reason_submitted" />
            <div class="w-[200px]"><text_input id="note" value="" phx-change="note_changed" /></div>
            <UI.button id="cancel" label="Cancel" phx-click="cancelled" />
            <button id="plain" phx-click="plain_pressed" accessibility_label="Plain">Plain</button>
          </:content>
        </Overlay.dialog>
      </div>
      """
    end
  end

  defp open_dialog(ui, confirm \\ "confirmed") do
    render(ui, TrashView, open: true, confirm: confirm)
    settle(ui)
  end

  test "Enter confirms a dialog as it opened, once however long it is held", %{ui: ui} do
    open_dialog(ui)
    press(ui, :enter, repeat: 3)
    settle(ui)

    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "confirmed"}}}
    refute_received {:gpui, ^ui, {:event, _event}}
  end

  test "Enter on a focused control in a dialog is the control's, never the confirmation",
       %{ui: ui} do
    open_dialog(ui)

    for {id, event} <- [
          {"cancel", "cancelled"},
          {"plain", "plain_pressed"},
          {"reason", "reason_submitted"},
          {"trash-close", "trash_changed"}
        ] do
      focus(ui, id)
      press(ui, :enter)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{event: ^event}}}
      refute_received {:gpui, ^ui, {:event, _event}}
    end
  end

  test "Enter in a dialog's field that doesn't take it types nothing into it", %{ui: ui} do
    open_dialog(ui)
    focus(ui, "note")
    press(ui, :enter)
    settle(ui)
    refute_received {:gpui, ^ui, {:event, _event}}

    type(ui, "x")
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{event: "note_changed", value: "x"}}}
  end

  test "Enter confirms after a click on the dialog's title or padding", %{ui: ui} do
    open_dialog(ui)
    advance(ui, 1_000)
    %{x: x, y: y} = bounds(ui, "reason")

    # The title is above the content, the padding beside it.
    for point <- [{x + 10, y - 18}, {x - 8, y + 10}] do
      focus(ui, "cancel")
      click(ui, point)
      press(ui, :enter)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "confirmed"}}}
      refute_received {:gpui, ^ui, {:event, _event}}
    end
  end

  test "Enter confirms after a click on a button that leaves the dialog open", %{ui: ui} do
    open_dialog(ui)
    advance(ui, 1_000)

    for {id, event} <- [{"cancel", "cancelled"}, {"plain", "plain_pressed"}] do
      click(ui, id)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{event: ^event}}}

      press(ui, :enter)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "confirmed"}}}
      refute_received {:gpui, ^ui, {:event, _event}}
    end
  end

  test "Enter in a dialog without phx-confirm doesn't reach the window's own shortcut",
       %{ui: ui} do
    open_dialog(ui, nil)
    press(ui, :enter)
    settle(ui)
    refute_received {:gpui, ^ui, {:event, _event}}
  end

  # The app opened it, with no trigger and nothing focused: there is no focus to give back.
  test "Tab goes to the page's first control after a dialog closes", %{ui: ui} do
    for id <- [nil, "cancel", "plain", "trash-close"] do
      open_dialog(ui)
      if id, do: focus(ui, id)
      settle(ui)
      render(ui, TrashView, open: false, confirm: nil)
      settle(ui)

      press(ui, :tab)
      press(ui, :enter)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "page_pressed"}}}
      refute_received {:gpui, ^ui, {:event, _event}}
      click(ui, "page")
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{event: "page_pressed"}}}
    end
  end

  # The click lets go of the focus, and the view closes the dialog in answer.
  test "Tab works after a clicked button closes the dialog", %{ui: ui} do
    for id <- ["plain", "cancel"] do
      open_dialog(ui)
      advance(ui, 1_000)
      click(ui, id)
      render(ui, TrashView, open: false, confirm: nil)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, _clicked}}

      press(ui, :tab)
      assert %{id: "page"} = accessible(ui, :focused)
      click(ui, "page")
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{event: "page_pressed"}}}
    end
  end

  test "a function key runs its command", %{ui: ui} do
    render(ui, TrashView, open: false, confirm: nil)
    settle(ui)
    press(ui, "f2")
    assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "rename"}}}
  end
end
