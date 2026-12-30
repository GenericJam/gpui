defmodule GPUI.Test.Native.CommandControlsTest do
  # A key pressed on a focused control does that control's one thing, not a plain-key window
  # command's too, on a page and in the items of a collection.
  use GPUI.Test,
    native: [
      size: {760, 300},
      commands: [
        GPUI.Command.new("play", "space"),
        GPUI.Command.new("open", "enter"),
        GPUI.Command.new("rotate", "r"),
        GPUI.Command.new("zoom", "z", priority: :window)
      ]
    ]

  defmodule ControlsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(%{kind: :page} = assigns), do: controls(assigns)

    def render(%{kind: :list} = assigns) do
      ~GPUI"""
      <UI.virtual_list id="rows" label="Rows" selected="a" item_height={44} phx-change="selected" class="h-[220px]">
        <UI.virtual_list_item id="a"><text>a</text></UI.virtual_list_item>
        <UI.virtual_list_item id="b">{controls(assigns)}</UI.virtual_list_item>
      </UI.virtual_list>
      """
    end

    def render(%{kind: :table} = assigns) do
      ~GPUI"""
      <UI.data_table id="rows" label="Rows" selected="a" total_count={2} offset={0} item_height={44} header_height={40} phx-change="selected" class="h-[220px]">
        <UI.table_column id="controls" label="Controls" width={740} />
        <UI.table_row id="a"><text>a</text></UI.table_row>
        <UI.table_row id="b">{controls(assigns)}</UI.table_row>
      </UI.data_table>
      """
    end

    def render(%{kind: :tree} = assigns) do
      ~GPUI"""
      <UI.tree id="rows" label="Rows" selected="a" total_count={2} offset={0} item_height={44} phx-change="selected" phx-toggle="toggled" class="h-[220px]">
        <UI.tree_item id="a" level={1}><text>a</text></UI.tree_item>
        <UI.tree_item id="b" level={1}>{controls(assigns)}</UI.tree_item>
      </UI.tree>
      """
    end

    def render(%{kind: :collection} = assigns) do
      ~GPUI"""
      <UI.virtual_collection id="rows" label="Rows" class="h-[220px]">
        <UI.virtual_item id="b" revision={1} style={[height: {:px, 44}]}>{controls(assigns)}</UI.virtual_item>
      </UI.virtual_collection>
      """
    end

    defp controls(_assigns) do
      ~GPUI"""
      <div class="flex items-center gap-2 w-[720px] h-[40px]">
        <UI.checkbox id="done" label="Done" checked={false} phx-change="checked" />
        <UI.button id="delete" label="Delete" phx-click="deleted" />
        <text_input id="note" class="w-[80px] h-[32px]" value="" phx-change="noted" />
        <div class="w-[80px]"><UI.input id="title" label="Title" value="" phx-change="noted" /></div>
        <div class="w-[120px]"><UI.select id="kind" label="Kind" value="x" options={options()} phx-change="chosen" /></div>
        <div class="w-[120px]"><UI.combobox id="tag" label="Tag" value="x" options={options()} phx-change="chosen" /></div>
      </div>
      """
    end

    defp options, do: [%{value: "x", label: "X"}, %{value: "y", label: "Y"}]
  end

  defp open(ui, kind) do
    render(ui, ControlsView, kind: kind)
    settle(ui)
  end

  for kind <- [:page, :list, :table, :tree, :collection] do
    test "Enter and Space on a focused button or checkbox only press it (#{kind})", %{ui: ui} do
      open(ui, unquote(kind))

      for key <- [:enter, :space] do
        focus(ui, "delete")
        press(ui, key)
        settle(ui)
        assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "deleted"}}}
        refute_received {:gpui, ^ui, {:event, _event}}

        # The checkbox is the Tab stop before the button.
        press(ui, "shift-tab")
        press(ui, key)
        settle(ui)
        assert_receive {:gpui, ^ui, {:event, %{event: "checked", value: true}}}
        refute_received {:gpui, ^ui, {:event, _event}}
      end
    end

    test "Enter and Space on a closed select or combobox run no command (#{kind})", %{ui: ui} do
      for key <- [:space, :enter], steps <- [1, 2] do
        open(ui, unquote(kind))
        focus(ui, "title")
        for _step <- 1..steps, do: press(ui, :tab)
        press(ui, key)
        settle(ui)
        refute_received {:gpui, ^ui, {:event, _event}}
        press(ui, :escape)
        settle(ui)
      end
    end

    test "typing in a field runs no plain-key command (#{kind})", %{ui: ui} do
      open(ui, unquote(kind))

      for id <- ["note", "title"] do
        focus(ui, id)
        settle(ui)

        for {text, value} <- [{"r", "r"}, {" ", "r "}, {"z", "r z"}] do
          type(ui, text)
          settle(ui)
          assert_receive {:gpui, ^ui, {:event, %{event: "noted", value: ^value}}}
          refute_received {:gpui, ^ui, {:event, _event}}
        end

        # Enter types no line break into it.
        press(ui, :enter)
        settle(ui)
        refute_received {:gpui, ^ui, {:event, _event}}
      end
    end

    test "a window-priority command still runs before a focused button (#{kind})", %{ui: ui} do
      open(ui, unquote(kind))
      focus(ui, "delete")
      press(ui, "z")
      assert_receive {:gpui, ^ui, {:event, %{type: :command, event: "zoom"}}}
    end
  end

  defmodule PageView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-2">
        <UI.radio_group id="plan" label="Plan" value="x" options={[%{value: "x", label: "X", disabled: true}, %{value: "y", label: "Y"}]} phx-change="chosen" />
        <div class="w-[300px] h-[80px]"><text_surface id="document" buffer={assigns.buffer} focus_request={assigns.focus} /></div>
      </div>
      """
    end
  end

  test "Space on a focused radio checks it, and Enter and Space run no command", %{ui: ui} do
    {:ok, buffer} = GPUI.Text.Buffer.new("")
    render(ui, PageView, buffer: buffer, focus: 0)
    settle(ui)
    # The checked radio is disabled, so the other one, unchecked, is the Tab stop.
    press(ui, :tab)
    press(ui, :space)
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{event: "chosen", value: "y"}}}
    press(ui, :enter)
    settle(ui)
    refute_received {:gpui, ^ui, {:event, %{type: :command}}}
  end

  test "typing in a text surface runs no plain-key command", %{ui: ui} do
    {:ok, buffer} = GPUI.Text.Buffer.new("")
    render(ui, PageView, buffer: buffer, focus: 1)
    settle(ui)

    for text <- ["r", " ", "z"] do
      type(ui, text)
      settle(ui)
    end

    press(ui, :enter)
    settle(ui)
    assert {:ok, %{text: "r z" <> _line_break}} = GPUI.Text.Buffer.snapshot(buffer)
    refute_received {:gpui, ^ui, {:event, %{type: :command}}}
  end
end
