defmodule GPUI.Test.Native.TextNodesTest do
  # Plain text reaches screen readers: each text run is an AccessKit label whose value is
  # its text, unless the node around it (a button, heading or status named by it) already
  # says it (#102).
  use GPUI.Test, native: [size: {480, 480}]

  defmodule FormView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2">
        <text class="text-xl font-semibold">Profile</text>
        <UI.field label="Display name" required={true} error={assigns.error}>
          <UI.input id="display-name" label="Display name" value="" phx-change="name_changed" />
        </UI.field>
        <UI.button id="save" label="Save" phx-click="save">Save</UI.button>
        <text class="text-sm">{assigns.status}</text>
      </div>
      """
    end
  end

  defmodule NamedView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2">
        <div id="title" accessibility_role="heading">Invoice <span>March</span></div>
        <div id="status" accessibility_role="status" accessibility_live="polite">{assigns.status}</div>
        <button id="scan" phx-click="scan">Scan</button>
        <button id="pdf" phx-click="pdf" accessibility_label="Save as PDF">Save</button>
        <button id="close" phx-click="close" accessibility_label="Close">×</button>
        <UI.checkbox id="copy" label="Send copy" checked={false} phx-change="copy">Send copy</UI.checkbox>
        <div class="flex gap-2"><text>Total:</text> <text>  42   items </text></div>
        <text class="hidden">Not shown</text>
      </div>
      """
    end
  end

  defmodule ListView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-1">
        {Enum.map(assigns.rows, &row(&1, assigns.action))}
        <UI.virtual_list id="records" label="Records" selected="item-1" item_height={24} phx-change="picked" class="h-[96px]">
          {Enum.map(1..20, &item/1)}
        </UI.virtual_list>
      </div>
      """
    end

    defp row(index, action) do
      ~GPUI"""
      <div class="flex gap-2 h-[16px]"><text>{"Row #{index}"}</text><text>{action}</text></div>
      """
    end

    defp item(index) do
      ~GPUI"""
      <UI.virtual_list_item id={"item-#{index}"}>
        <div class="h-[24px]"><text>{"Item #{index}"}</text></div>
      </UI.virtual_list_item>
      """
    end
  end

  defmodule OverlayView do
    use GPUI.View

    alias GPUI.UI.Overlay

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2">
        <Overlay.popover
          id="account-popover"
          label="Account"
          open={assigns.popover_open}
          phx-change="popover_changed"
        >
          <:trigger>Account</:trigger>
          <:content>
            <text>Account</text>
          </:content>
        </Overlay.popover>
        <Overlay.dropdown_menu
          id="file-menu"
          label="File"
          open={false}
          phx-change="menu_changed"
          phx-select="menu_selected"
        >
          <:trigger>File</:trigger>
          <:item value="new">New file</:item>
        </Overlay.dropdown_menu>
        <Overlay.dialog
          id="settings-dialog"
          title="Settings"
          open={false}
          width={300}
          phx-change="dialog_changed"
        >
          <:trigger>Settings</:trigger>
          <:content>
            <text>Settings content</text>
          </:content>
        </Overlay.dialog>
      </div>
      """
    end
  end

  test "each text run is a text node with its text", %{ui: ui} do
    render(ui, FormView, error: nil, status: "Saved")

    assert aria_snapshot(ui) == """
           - text: Profile
           - text: Display name (required)
           - textbox "Display name" #display-name
           - button "Save" #save
           - text: Saved
           """

    # AccessKit's static text: a label whose value is the text, which the platform
    # adapters read as its name.
    assert [%{role: "text", name: "Saved", value: nil}] =
             ui |> raw_nodes() |> Enum.filter(&(&1.name == "Saved"))

    # A validation message that appears is read too.
    render(ui, FormView, error: "Enter a display name.", status: "Not saved")
    assert accessible(ui, role: :text, name: "Error: Enter a display name.")
    assert accessible(ui, role: :text, name: "Not saved")
  end

  test "text a named node says isn't read twice", %{ui: ui} do
    render(ui, NamedView, status: "Saved")

    assert aria_snapshot(ui) == """
           - heading "Invoice March" #title
           - status "Saved" #status [live=polite]: Saved
           - button "Scan" #scan
           - button "Save as PDF" #pdf
           - button "Close" #close:
             - text: ×
           - checkbox "Send copy"
           - text: Total:
           - text: 42 items
           """
  end

  test "text nodes keep their ids across re-renders and don't collide in lists", %{ui: ui} do
    rows = Enum.to_list(1..12)
    render(ui, ListView, rows: rows, action: "Delete")
    before = text_ids(ui)

    # Twelve rows of the same "Delete": twelve nodes, each with an id of its own (GPUI
    # drops a node whose id another node of the frame has).
    deletes = Enum.filter(before, fn {name, _id} -> name == "Delete" end)
    assert length(deletes) == 12
    assert before |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() == length(before)

    # The virtual list's options are named by their text, which isn't read twice.
    assert aria_snapshot(ui, within: "records") == """
           - listbox "Records" #records:
             - listboxoption "Item 1"
             - listboxoption "Item 2"
             - listboxoption "Item 3"
             - listboxoption "Item 4"
           """

    # A re-render keeps every node's id, also where the text changed: assistive
    # technology sees the same nodes, with their new text.
    render(ui, ListView, rows: rows, action: "Remove")
    after_ = text_ids(ui)
    assert Enum.map(after_, &elem(&1, 1)) == Enum.map(before, &elem(&1, 1))
    assert Enum.count(after_, fn {name, _id} -> name == "Remove" end) == 12
  end

  test "overlay triggers suppress duplicate bare text and restore context for content", %{ui: ui} do
    render(ui, OverlayView, popover_open: false)

    assert aria_snapshot(ui) == """
           - button "Account"
           - button "File"
           - button "Settings"
           """

    # Opening the popover keeps the trigger without a duplicate text node while
    # restoring `said` so content text matching the trigger's label is still exposed.
    render(ui, OverlayView, popover_open: true)

    assert aria_snapshot(ui) == """
           - button "Account" [expanded]
           - button "File"
           - button "Settings"
           - text: Account
           """
  end

  defp raw_nodes(ui), do: GPUI.Test.NativeSession.accessibility(ui)

  defp text_ids(ui) do
    for %{role: "text", name: name, node_id: id} <- raw_nodes(ui), do: {name, id}
  end
end
