defmodule GPUI.Native.CollectionClicksE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Runtime
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 3]

  @moduletag :e2e
  @moduletag timeout: 60_000

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-clicks-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  # A bar that a click dismisses, as tall as a row, over a list, a table (without a header)
  # or a tree, which moves up when the bar goes.
  defmodule RowsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full bg-white text-slate-900">
        {if assigns.bar, do: [bar(assigns)], else: []}
        {collection(assigns)}
      </div>
      """
    end

    defp bar(_assigns) do
      ~GPUI"""
      <div id="bar" class="flex-none w-full h-[48px] bg-amber-200" phx-click="dismissed"><text>Dismiss</text></div>
      """
    end

    defp collection(%{kind: :list} = assigns) do
      ~GPUI"""
      <UI.virtual_list id="rows" label="Rows" selected={assigns.selected} item_height={48} phx-change="selected" phx-activate="activated" class="h-[200px]">
        <UI.virtual_list_item id="a">{row("a")}</UI.virtual_list_item>
        <UI.virtual_list_item id="b">{row("b")}</UI.virtual_list_item>
      </UI.virtual_list>
      """
    end

    defp collection(%{kind: :table} = assigns) do
      ~GPUI"""
      <UI.data_table id="rows" label="Rows" selected={assigns.selected} total_count={2} offset={0} item_height={48} header_height={24} phx-change="selected" phx-activate="activated" class="h-[200px]">
        <UI.table_column id="name" label="Name" width={400} />
        <UI.table_row id="a">{row("a")}</UI.table_row>
        <UI.table_row id="b">{row("b")}</UI.table_row>
      </UI.data_table>
      """
    end

    defp collection(%{kind: :tree} = assigns) do
      ~GPUI"""
      <UI.tree id="rows" label="Rows" selected={assigns.selected} total_count={2} offset={0} item_height={48} phx-change="selected" phx-activate="activated" phx-toggle="toggled" class="h-[200px]">
        <UI.tree_item id="a" level={1}>{row("a")}</UI.tree_item>
        <UI.tree_item id="b" level={1}>{row("b")}</UI.tree_item>
      </UI.tree>
      """
    end

    defp row(id) do
      assigns = %{id: id}

      ~GPUI"""
      <div class="flex items-center gap-3 w-full h-[48px]">
        <div id={"name-" <> assigns.id} class="w-[80px] h-[40px]"><text>{"Row " <> assigns.id}</text></div>
        <UI.button id={"more-" <> assigns.id} label="More" phx-click="pressed" />
        <UI.checkbox id={"done-" <> assigns.id} label="Done" checked={false} phx-change="pressed" />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("dismissed", _event, assigns), do: {:noreply, %{assigns | bar: false}}

    def handle_event("selected", %{value: id}, assigns),
      do: {:noreply, %{assigns | selected: id}}

    def handle_event(_event, _payload, assigns), do: {:noreply, assigns}
  end

  defmodule RowsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{kind: kind}) do
      {:ok,
       [
         window "GPUI Collection Clicks E2E #{System.unique_integer([:positive])}" do
           size(480, 320)
           root(RowsView, kind: kind, bar: true, selected: nil)
         end
       ]}
    end
  end

  for kind <- [:list, :table, :tree] do
    test "a double-click opens a #{kind} row, and not from a control in it",
         %{desktop: desktop} do
      runtime = start_runtime!(desktop, RowsApp, args: %{kind: unquote(kind)})
      Inspector.settle(runtime)

      for control <- ["more-a", "done-a"] do
        assert ["pressed", "pressed"] = events(Inspector.dblclick(runtime, control))
      end

      assert ["selected", "selected", "activated"] =
               events(Inspector.dblclick(runtime, "name-a"))
    end

    # The system counts the second click with the first, on the bar, by its place.
    test "a double-click that starts outside a #{kind} opens nothing, whatever was clicked before",
         %{desktop: desktop} do
      runtime = start_runtime!(desktop, RowsApp, args: %{kind: unquote(kind)})
      Inspector.settle(runtime)
      [%{x: x, y: y}] = Inspector.find(runtime, test_id: "name-a")
      point = {x + 5, y + 5 - 48}

      assert ["selected"] = events(Inspector.click(runtime, "name-a"))
      press(runtime, point, 1)
      assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:bar], equals: false)
      Inspector.settle(runtime)

      assert ["selected", "dismissed"] = heard(runtime)
      press(runtime, point, 2)
      Inspector.settle(runtime)
      assert ["selected"] = heard(runtime)
    end
  end

  defp events(%{events: events}), do: Enum.map(events, & &1.event)

  defp press(runtime, {x, y}, count) do
    window_id = hd(Inspector.windows(runtime)).id
    :ok = Runtime.inject_input(runtime, window_id, %{kind: "move", x: x, y: y})

    for kind <- ["down", "up"] do
      input = %{kind: kind, x: x, y: y, button: "left", clicks: count}
      :ok = Runtime.inject_input(runtime, window_id, input)
    end
  end

  defp heard(runtime) do
    receive do
      {:gpui, ^runtime, %Runtime.Update{events: events}} ->
        Enum.map(events, & &1.event) ++ heard(runtime)
    after
      300 -> []
    end
  end
end
