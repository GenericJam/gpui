defmodule GPUI.Test.Native.CollectionControlsTest do
  # Controls in the rows of a list, a table and a tree: their clicks and their Enter are
  # theirs, not the row's.
  use GPUI.Test, native: [size: {640, 260}]

  defmodule RowsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(%{kind: :list} = assigns) do
      ~GPUI"""
      <UI.virtual_list id="rows" label="Rows" selected={assigns.selected} item_height={44} phx-change="selected" phx-activate="activated" class="h-[220px]">
        <UI.virtual_list_item id="a">{row(assigns, "a")}</UI.virtual_list_item>
        <UI.virtual_list_item id="b">{row(assigns, "b")}</UI.virtual_list_item>
      </UI.virtual_list>
      """
    end

    def render(%{kind: :table} = assigns) do
      ~GPUI"""
      <UI.data_table id="rows" label="Rows" selected={assigns.selected} total_count={2} offset={0} item_height={44} header_height={40} phx-change="selected" phx-activate="activated" class="h-[220px]">
        <UI.table_column id="controls" label="Controls" width={600} />
        <UI.table_row id="a">{row(assigns, "a")}</UI.table_row>
        <UI.table_row id="b">{row(assigns, "b")}</UI.table_row>
      </UI.data_table>
      """
    end

    def render(%{kind: :tree} = assigns) do
      ~GPUI"""
      <UI.tree id="rows" label="Rows" selected={assigns.selected} total_count={2} offset={0} item_height={44} phx-change="selected" phx-activate="activated" phx-toggle="toggled" class="h-[220px]">
        <UI.tree_item id="a" level={1}>{row(assigns, "a")}</UI.tree_item>
        <UI.tree_item id="b" level={1}>{row(assigns, "b")}</UI.tree_item>
      </UI.tree>
      """
    end

    # The controls are in one row, the selection on the other.
    defp row(%{selected: id}, id), do: ~GPUI"<text>selected</text>"

    defp row(_assigns, _id) do
      ~GPUI"""
      <div class="flex items-center gap-2 w-[560px] h-[40px]">
        <div id="name" class="w-[60px] h-[40px]"><text>name</text></div>
        <UI.button id="delete" label="Delete" phx-click="pressed" />
        <UI.button id="idle" label="Idle" disabled={true} phx-click="pressed" />
        <UI.checkbox id="done" label="Done" checked={false} phx-change="pressed" />
        <UI.switch id="on" label="On" checked={false} phx-change="pressed" />
        <text_input id="note" class="w-[80px] h-[32px]" value="" phx-change="noted" />
        <div class="w-[80px]"><UI.input id="title" label="Title" value="" phx-change="noted" /></div>
      </div>
      """
    end
  end

  for kind <- [:list, :table, :tree] do
    test "Enter or Space on a control in a #{kind} row neither activates nor selects a row", %{
      ui: ui
    } do
      render(ui, RowsView, kind: unquote(kind), selected: "b")
      settle(ui)

      for key <- [:enter, :space] do
        focus(ui, "delete")
        press(ui, key)
        settle(ui)
        assert_receive {:gpui, ^ui, {:event, %{event: "pressed"}}}
        refute_received {:gpui, ^ui, {:event, _event}}
      end

      focus(ui, "note")
      press(ui, :space)
      settle(ui)
      assert_receive {:gpui, ^ui, {:event, %{event: "noted", value: " "}}}

      press(ui, :enter)
      settle(ui)
      refute_received {:gpui, ^ui, {:event, %{event: "selected"}}}
      refute_received {:gpui, ^ui, {:event, %{event: "activated"}}}

      # The collection itself has the focus.
      focus(ui, "rows")
      press(ui, :enter)
      assert_receive {:gpui, ^ui, {:event, %{event: "activated", value: "b"}}}
    end

    test "a click on a control in a #{kind} row doesn't select the row", %{ui: ui} do
      render(ui, RowsView, kind: unquote(kind), selected: "b")
      settle(ui)

      for id <- ["delete", "done", "on"] do
        click(ui, id)
        settle(ui)
        assert_receive {:gpui, ^ui, {:event, %{event: "pressed"}}}
        refute_received {:gpui, ^ui, {:event, _event}}
      end

      click(ui, "idle")
      settle(ui)
      refute_received {:gpui, ^ui, {:event, _event}}

      # A field keeps the focus the click gave it.
      for id <- ["note", "title"] do
        click(ui, id)
        settle(ui)
        type(ui, "x")
        settle(ui)
        assert_receive {:gpui, ^ui, {:event, %{event: "noted", value: "x"}}}
        refute_received {:gpui, ^ui, {:event, %{event: "selected"}}}
      end

      click(ui, "name")
      assert_receive {:gpui, ^ui, {:event, %{event: "selected", value: "a"}}}
    end

    # The list draws its first row once more, alone, to measure it.
    test "a field in a later #{kind} row keeps the focus and what was typed", %{ui: ui} do
      render(ui, RowsView, kind: unquote(kind), selected: "a")
      settle(ui)

      for id <- ["note", "title"] do
        click(ui, id)
        settle(ui)

        for {text, value} <- [{"x", "x"}, {"y", "xy"}] do
          type(ui, text)
          settle(ui)
          assert_receive {:gpui, ^ui, {:event, %{event: "noted", value: ^value}}}
        end
      end
    end
  end
end
