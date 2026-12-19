defmodule GPUI.Native.ScrollE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 60_000

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-scroll-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  # Twenty 30-point rows in a 120-point list: 600 of content, scrolled up to 480 down.
  defmodule ListView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[20px] gap-[10px] bg-slate-900 text-white">
        <div class="flex gap-[8px]">
          <button id="to-bottom" class="px-[8px] h-[24px] bg-slate-700" phx-click="to_bottom"><text>Bottom</text></button>
          <button id="to-row" class="px-[8px] h-[24px] bg-slate-700" phx-click="to_row"><text>Row 12</text></button>
          <button id="to-offset" class="px-[8px] h-[24px] bg-slate-700" phx-click="to_offset"><text>90</text></button>
          <button id="toggle" class="px-[8px] h-[24px] bg-slate-700" phx-click="toggle"><text>Toggle</text></button>
        </div>
        <scroll
          :if={assigns.shown}
          id="list"
          class="flex flex-col w-[240px] h-[120px] bg-slate-800"
          scroll_request={assigns.request}
          scroll_top={assigns.top}
          scroll_to={assigns.to}
          phx-scroll="scrolled"
        >
          {Enum.map(0..19, &row/1)}
        </scroll>
      </div>
      """
    end

    defp row(n) do
      assigns = %{n: n}

      ~GPUI"""
      <div id={"row-#{assigns.n}"} class="w-full h-[30px] shrink-0 px-[8px]"><text>Row {assigns.n}</text></div>
      """
    end

    @impl GPUI.View
    def handle_event("scrolled", %{value: value}, assigns),
      do: {:noreply, %{assigns | offset: value.offset_y}}

    def handle_event("to_bottom", _event, assigns), do: {:noreply, request(assigns, to: "bottom")}
    def handle_event("to_row", _event, assigns), do: {:noreply, request(assigns, to: "row-12")}

    def handle_event("to_offset", _event, assigns),
      do: {:noreply, request(assigns, to: nil, top: 90)}

    def handle_event("toggle", _event, assigns),
      do: {:noreply, %{assigns | shown: not assigns.shown}}

    defp request(assigns, changes),
      do: assigns |> Map.merge(Map.new(changes)) |> Map.update!(:request, &(&1 + 1))
  end

  defmodule ListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      assigns = [shown: true, request: 0, top: 0, to: nil, offset: nil]

      {:ok,
       [
         window "GPUI Scroll E2E #{System.unique_integer([:positive])}" do
           size(420, 320)
           root(ListView, assigns)
         end
       ]}
    end
  end

  # A component as one of the list's own children, past the bottom of its view.
  defmodule ButtonListView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[20px] bg-slate-900 text-white">
        <scroll id="list" class="flex flex-col w-[240px] h-[120px] bg-slate-800">
          <div :for={n <- 0..9} id={"row-#{n}"} class="w-full h-[30px] shrink-0"><text>Row {n}</text></div>
          <GPUI.UI.button id="last" label="Last" phx-click="last" />
        </scroll>
        <text id="clicked">{if assigns.last, do: "Clicked", else: "Waiting"}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("last", _event, assigns), do: {:noreply, %{assigns | last: true}}
  end

  defmodule ButtonListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Scroll Button E2E #{System.unique_integer([:positive])}" do
           size(420, 320)
           root(ButtonListView, last: false)
         end
       ]}
    end
  end

  # A view that never renders again: what the list shows needs no further input. It asks
  # for row 12 from the start, and is lighter while hovered.
  defmodule StillView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[20px] bg-slate-900 text-white">
        <scroll id="list" class="flex flex-col w-[240px] h-[120px] bg-slate-800 hover:bg-slate-700" scroll_request={1} scroll_to="row-12">
          <div :for={n <- 0..19} id={"row-#{n}"} class="w-full h-[30px] shrink-0"><text>Row {n}</text></div>
        </scroll>
      </div>
      """
    end
  end

  defmodule StillApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Scroll Still E2E #{System.unique_integer([:positive])}" do
           size(420, 320)
           root(StillView)
         end
       ]}
    end
  end

  defp list(runtime) do
    [list] = Inspector.find(runtime, test_id: "list")
    list
  end

  defp offset_reported(runtime, offset),
    do: Inspector.expect(runtime, nil, assigns: [:offset], equals: offset)

  test "the wheel scrolls the list, which reports its offset to the view and the inspector",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ListApp)
    Inspector.settle(runtime)

    assert %{scroll: %{offset: [+0.0, +0.0], max: [+0.0, 480.0], thumb: [_x, _y, _w, thumb_h]}} =
             list(runtime)

    assert_in_delta thumb_h, 120 * 120 / 600, 0.5
    assert %{pass: true} = offset_reported(runtime, 0.0)

    assert %{scrolled: %{target: "scrollable #list", offset: [+0.0, 90.0], moved: [+0.0, 90.0]}} =
             Inspector.scroll(runtime, "list", {0, 90})

    assert %{pass: true} = offset_reported(runtime, 90.0)
    assert [%{visible: false}] = Inspector.find(runtime, test_id: "row-1")

    # Up past the top: as far as it goes, and no farther.
    assert %{scrolled: %{offset: [+0.0, +0.0], moved: [+0.0, -90.0]}} =
             Inspector.scroll(runtime, "list", {0, -200})

    # Scrolled into view by the inspector, the row is shown and the list says where it is.
    assert %{visible: true, scrolled: %{target: "scrollable #list", offset: [+0.0, y]}} =
             Inspector.scroll_to(runtime, "row-15")

    assert y > 300
    assert %{pass: true} = offset_reported(runtime, y)
  end

  test "the view scrolls the list to the bottom, an element or an offset", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ListApp)
    Inspector.settle(runtime)

    # Row 12 is above the view at the bottom: scrolled up just enough, it is at the top.
    for {button, offset} <- [{"to-bottom", 480.0}, {"to-row", 360.0}, {"to-offset", 90.0}] do
      Inspector.click(runtime, button)
      assert %{pass: true} = offset_reported(runtime, offset)
      assert %{scroll: %{offset: [+0.0, ^offset]}} = list(runtime)
    end

    assert [%{visible: true}] = Inspector.find(runtime, test_id: "row-3")
    assert [%{visible: false}] = Inspector.find(runtime, test_id: "row-1")
  end

  test "dragging the scrollbar's thumb scrolls the list", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ListApp)
    Inspector.settle(runtime)

    %{x: x, y: y, height: height, scroll: %{thumb: [tx, ty, tw, th]}} = list(runtime)
    grip = {tx + tw / 2, ty + th / 2}
    # The thumb's travel is the track's height less its own: the whole of it is the end.
    Inspector.drag(runtime, grip, {tx + tw / 2, y + height - th / 2})
    assert %{scroll: %{offset: [+0.0, 480.0]}} = list(runtime)
    assert %{pass: true} = offset_reported(runtime, 480.0)

    # A click on the track above the thumb pages up.
    Inspector.click(runtime, {x + 235, y + 5})
    assert %{scroll: %{offset: [+0.0, offset]}} = list(runtime)
    assert_in_delta offset, 480 - 96, 0.5
  end

  # A component draws itself: it is inspected where its scrolled container draws it.
  test "a button in the list is scrolled to and clicked where it is drawn",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ButtonListApp)
    Inspector.settle(runtime)

    assert [%{visible: false}] = Inspector.find(runtime, test_id: "last")
    Inspector.click(runtime, "last")
    assert %{pass: true} = Inspector.expect(runtime, "clicked", text: "Clicked")
    assert %{scroll: %{offset: [+0.0, offset], max: [+0.0, offset]}} = list(runtime)
  end

  test "a list that overflows from the start shows its scrollbar and the row asked for, unprompted",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: StillApp)
    Inspector.settle(runtime)

    # Row 12 (360 to 390) was below the view: scrolled just enough, it is at its bottom.
    assert %{scroll: %{offset: [+0.0, 270.0], thumb: [_, _, _, _]}} = list(runtime)
    assert [%{visible: true}] = Inspector.find(runtime, test_id: "row-12")

    # Hovered low in its view, scrolled far down: the list itself is hovered.
    %{x: x, y: y, height: height} = list(runtime)
    Inspector.hover(runtime, {x + 20, y + height - 10})
    assert %{pass: true} = Inspector.expect(runtime, "list", interaction: "hover")
  end

  test "a list shown again after it was gone starts at the top", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ListApp)
    Inspector.settle(runtime)

    Inspector.scroll(runtime, "list", {0, 150})
    assert %{scroll: %{offset: [+0.0, 150.0]}} = list(runtime)

    Inspector.click(runtime, "toggle")
    assert Inspector.find(runtime, test_id: "list") == []
    Inspector.click(runtime, "toggle")

    assert %{pass: true} = Inspector.expect(runtime, "row-0", visible: true)
    assert %{scroll: %{offset: [+0.0, +0.0]}} = list(runtime)
  end

  # Twenty pages to reorder in one 120-point list: each row is a drop target with a grip
  # to drag it by. Rows 4 and on start below the view.
  defmodule PagesView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[20px] bg-slate-900 text-white">
        <scroll id="list" class="flex flex-col w-[240px] h-[120px] bg-slate-800">
          <div :for={n <- 0..19} id={"row-#{n}"} class="flex w-full h-[30px] shrink-0 gap-[8px]" phx-item-drop="dropped" drop_axis="vertical">
            <div id={"grip-#{n}"} drag_id={"page-#{n}"} drag_label={"Page #{n}"} class="w-[20px] h-[20px] bg-slate-600"></div>
            <text>Page {n}</text>
          </div>
        </scroll>
        <text id="dropped">{assigns.dropped}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("dropped", %{value: [page, row, _side]}, assigns),
      do: {:noreply, %{assigns | dropped: "#{page} on #{row}"}}
  end

  defmodule PagesApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Scroll Drag E2E #{System.unique_integer([:positive])}" do
           size(420, 320)
           root(PagesView, dropped: "none")
         end
       ]}
    end
  end

  # Scrolling row 15 into view first would scroll grip 1 away (and press whatever grip
  # took its place): the drag holds the button and turns the wheel, as a person does.
  test "a drag to a row out of view in the same list scrolls it while the button is held",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PagesApp)
    Inspector.settle(runtime)

    result = Inspector.drag(runtime, "grip-1", "row-15")
    assert %{pass: true} = Inspector.expect(runtime, "dropped", text: "page-1 on row-15")

    assert %{outcome: "dropped on row-15" <> _, scrolled: %{target: "scrollable #list"}} = result
    assert %{offset: [+0.0, offset], moved: [+0.0, offset]} = result.scrolled
    assert offset > 0

    # Back up to a row above the view: the wheel turns the other way.
    assert %{outcome: "dropped on row-0" <> _} = Inspector.drag(runtime, "grip-14", "row-0")
    assert %{pass: true} = Inspector.expect(runtime, "dropped", text: "page-14 on row-0")
  end

  test "a press held across a scroll keeps its drag: down, move, scroll, up",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PagesApp)
    Inspector.settle(runtime)

    [x, y] = Inspector.down(runtime, "grip-2").point
    Inspector.move(runtime, {x, y + 8}, button: "left")
    assert %{scrolled: %{offset: [+0.0, 300.0]}} = Inspector.scroll(runtime, "list", {0, 300})
    assert %{pass: true} = Inspector.expect(runtime, "row-13", visible: true)
    Inspector.up(runtime, "row-13")
    assert %{pass: true} = Inspector.expect(runtime, "dropped", text: "page-2 on row-13")
  end

  # The same pages in a list that draws only the items in view: page 55 isn't drawn until
  # the list scrolls to it, with the button held.
  defmodule VirtualPagesView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[20px] bg-slate-900 text-white">
        <UI.virtual_collection id="pages" label="Pages" class="w-[240px] h-[150px] bg-slate-800">
          {Enum.map(0..59, &page/1)}
        </UI.virtual_collection>
        <text id="dropped">{assigns.dropped}</text>
      </div>
      """
    end

    defp page(n) do
      assigns = %{n: n}

      ~GPUI"""
      <UI.virtual_item id={"item-#{assigns.n}"}>
        <div id={"row-#{assigns.n}"} class="flex w-full h-[30px] gap-[8px]" phx-item-drop="dropped" drop_axis="vertical">
          <div id={"grip-#{assigns.n}"} drag_id={"page-#{assigns.n}"} class="w-[20px] h-[20px] bg-slate-600"></div>
          <text>Page {assigns.n}</text>
        </div>
      </UI.virtual_item>
      """
    end

    @impl GPUI.View
    def handle_event("dropped", %{value: [page, row, _side]}, assigns),
      do: {:noreply, %{assigns | dropped: "#{page} on #{row}"}}
  end

  defmodule VirtualPagesApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Virtual Drag E2E #{System.unique_integer([:positive])}" do
           size(420, 320)
           root(VirtualPagesView, dropped: "none")
         end
       ]}
    end
  end

  test "a drag to an item a virtual list doesn't draw yet scrolls the list to it, held",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: VirtualPagesApp)
    Inspector.settle(runtime)
    assert Inspector.find(runtime, test_id: "row-55") == []

    assert %{outcome: "dropped on row-55" <> _} = Inspector.drag(runtime, "grip-1", "row-55")
    assert %{pass: true} = Inspector.expect(runtime, "dropped", text: "page-1 on row-55")
  end
end
