defmodule GPUI.Test.Native.ScrollTest do
  use GPUI.Test, native: [size: {320, 240}]

  # Ten 30-point rows in a 100-point view: 300 of content, scrolled up to 200 down.
  defmodule ListView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      assigns =
        Map.merge(
          %{
            show: true,
            rows: 10,
            scrollbar: true,
            height: 100,
            request: 0,
            top: 0,
            to: nil,
            event: "scrolled",
            role: nil,
            label: nil,
            motion: 0
          },
          assigns
        )

      ~GPUI"""
      <div class="flex flex-col w-full h-full">
        <scroll
          :if={assigns.show}
          id="pane"
          class={"flex flex-col w-[200px] h-[#{assigns.height}px]"}
          accessibility_role={assigns.role}
          accessibility_label={assigns.label}
          motion_request={assigns.motion}
          motion_duration={100}
          motion_from_y={16}
          scrollbar={assigns.scrollbar}
          scroll_request={assigns.request}
          scroll_top={assigns.top}
          scroll_to={assigns.to}
          phx-scroll={assigns.event}
        >
          {Enum.map(0..(assigns.rows - 1)//1, &row/1)}
        </scroll>
      </div>
      """
    end

    defp row(n) do
      assigns = %{n: n}

      ~GPUI"""
      <div id={"row-#{assigns.n}"} class="w-full h-[30px] shrink-0"><text>Row {assigns.n}</text></div>
      """
    end
  end

  defmodule AnonymousScrollView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full">
        <scroll class="flex flex-col w-[200px] h-[100px]">
          <text>Notes</text>
          <button id="action" phx-click="save">Save</button>
        </scroll>
      </div>
      """
    end
  end

  defp default_scroll_role do
    if match?({:unix, :darwin}, :os.type()), do: "group", else: "scrollview"
  end

  test "wheel scrolling reports the offset at once, then at most every 50 ms with the last",
       %{ui: ui} do
    render(ui, ListView, [])
    settle(ui)

    assert_receive {:gpui, ^ui,
                    {:event,
                     %{
                       type: :scroll,
                       event: "scrolled",
                       value: %{
                         offset_y: +0.0,
                         max_offset_y: 200.0,
                         viewport_height: 100.0,
                         content_height: 300.0
                       }
                     }}}

    scroll(ui, "pane", delta: {0, -40})
    assert_in_delta bounds(ui, "row-2").y, 20, 0.1
    # Within 50 ms of the first report: held back, and replaced by the next offset.
    refute_receive {:gpui, ^ui, {:event, %{type: :scroll}}}, 50
    scroll(ui, "pane", delta: {0, -40})
    advance(ui, 50)

    assert_receive {:gpui, ^ui, {:event, %{type: :scroll, value: %{offset_y: 80.0}}}}
    refute_received {:gpui, ^ui, {:event, %{type: :scroll}}}

    # A quiet container sends a change at once again, and stops at the end of its content.
    advance(ui, 50)
    scroll(ui, "pane", delta: {0, -500})
    assert_receive {:gpui, ^ui, {:event, %{type: :scroll, value: %{offset_y: 200.0}}}}
    assert_in_delta bounds(ui, "row-9").y, 70, 0.1
  end

  test "a held report goes to the container's binding then, and nowhere once it is gone",
       %{ui: ui} do
    render(ui, ListView, [])
    settle(ui)
    assert_receive {:gpui, ^ui, {:event, %{type: :scroll, event: "scrolled"}}}

    # Held back (within 50 ms of the first), then the binding changes.
    scroll(ui, "pane", delta: {0, -40})
    render(ui, ListView, event: "moved")
    advance(ui, 50)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :scroll, event: "moved", value: %{offset_y: 40.0}}}}

    refute_received {:gpui, ^ui, {:event, %{type: :scroll, event: "scrolled"}}}

    # Held back, then the container goes.
    scroll(ui, "pane", delta: {0, -40})
    render(ui, ListView, event: "moved", show: false)
    advance(ui, 50)
    refute_receive {:gpui, ^ui, {:event, %{type: :scroll}}}, 50
  end

  test "the view scrolls to an offset, the top, the bottom or an element, once per request",
       %{ui: ui} do
    render(ui, ListView, request: 1, top: 120)
    settle(ui)
    assert_in_delta bounds(ui, "row-4").y, 0, 0.1
    assert_receive {:gpui, ^ui, {:event, %{type: :scroll, value: %{offset_y: 120.0}}}}

    # The same request again leaves the offset to the user.
    scroll(ui, "pane", delta: {0, 30})
    render(ui, ListView, request: 1, top: 120)
    settle(ui)
    assert_in_delta bounds(ui, "row-3").y, 0, 0.1

    for {assigns, row, y} <- [
          {[request: 2, to: "bottom"], "row-9", 70},
          {[request: 3, to: "row-1"], "row-1", 0},
          {[request: 4, to: "row-8"], "row-8", 70},
          {[request: 5, to: "top"], "row-0", 0},
          # Past the end of the content: as far as it goes.
          {[request: 6, top: 1_000], "row-9", 70}
        ] do
      render(ui, ListView, assigns)
      settle(ui)
      assert_in_delta bounds(ui, row).y, y, 0.1, "#{inspect(assigns)}: #{row}"
    end
  end

  test "an id no element inside has scrolls nowhere, now or later", %{ui: ui} do
    render(ui, ListView, rows: 3)
    settle(ui)
    render(ui, ListView, rows: 3, request: 1, to: "row-8")
    settle(ui)
    render(ui, ListView, rows: 10, request: 1, to: "row-8")
    settle(ui)
    assert_in_delta bounds(ui, "row-0").y, 0, 0.1
  end

  test "the scrollbar takes a gutter only while the content overflows, pages and drags",
       %{ui: ui} do
    render(ui, ListView, rows: 3)
    settle(ui)
    assert_in_delta bounds(ui, "row-0").width, 200, 0.1

    render(ui, ListView, [])
    settle(ui)
    assert_in_delta bounds(ui, "row-0").width, 190, 0.1

    # Below the thumb (the top third of the track): a page down, 80 points.
    click(ui, {195, 90})
    assert_in_delta bounds(ui, "row-0").y, -80, 0.1

    # The thumb (a third of the track) now spans 26.7 to 60: dragged up past the top of
    # the track, the content follows to its top.
    drag(ui, {195, 40}, {195, 0})
    assert_in_delta bounds(ui, "row-0").y, 0, 0.1

    # Dragged down two thirds of its travel: two thirds of the way down.
    drag(ui, {195, 10}, {195, 10 + 2 / 3 * (100 - 100 / 3)})
    assert_in_delta bounds(ui, "row-0").y, -133.3, 0.5

    render(ui, ListView, scrollbar: false)
    settle(ui)
    assert_in_delta bounds(ui, "row-0").width, 200, 0.1
  end

  test "a scrollbar over the content takes no room, pages and drags", %{ui: ui} do
    render(ui, ListView, scrollbar: "always")
    settle(ui)
    assert_in_delta bounds(ui, "row-0").width, 200, 0.1

    # Its track is 88 points from 6 down, the thumb a third of it. Below: a page down.
    click(ui, {193, 90})
    assert_in_delta bounds(ui, "row-0").y, -70.4, 0.5
    drag(ui, {193, 40}, {193, 0})
    assert_in_delta bounds(ui, "row-0").y, 0, 0.1
    drag(ui, {193, 10}, {193, 100})
    assert_in_delta bounds(ui, "row-0").y, -200, 0.1
  end

  # The whole track is a few points high, and still pages and drags to both ends.
  for height <- [8, 12, 13, 18, 24, 30] do
    test "a scrollbar over a view #{height} points high still scrolls it", %{ui: ui} do
      height = unquote(height)
      last = -(300 - height)
      render(ui, ListView, scrollbar: "always", height: height)
      settle(ui)

      # Below the thumb: a page down. Then held there: as far as the content goes.
      click(ui, {193, height * 0.7})
      paged = bounds(ui, "row-0").y
      assert paged < 0 and paged > last
      drag(ui, {193, height * 0.3}, {193, 200})
      assert_in_delta bounds(ui, "row-0").y, last, 0.1

      # A drag from there is a drag, not a jump to the top.
      drag(ui, {193, height * 0.7}, {193, height * 0.7 + 1})
      assert_in_delta bounds(ui, "row-0").y, last, 0.1
      drag(ui, {193, height * 0.7}, {193, -200})
      assert_in_delta bounds(ui, "row-0").y, 0, 0.1
    end
  end

  # Rows with a control at their right end, where the scrollbar is drawn.
  defmodule CoveredView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(%{around: :titled} = assigns) do
      ~GPUI"""
      <div id="panel" title="Panel" class="w-[240px] h-[180px]">{collection(assigns)}</div>
      """
    end

    # Shown while the pointer is on the panel.
    def render(%{around: :reveal} = assigns) do
      ~GPUI"""
      <div id="panel" class="group w-[240px] h-[180px]">
        <div class="invisible group-hover:visible">{collection(assigns)}</div>
      </div>
      """
    end

    def render(%{around: :dialog} = assigns) do
      ~GPUI"""
      <UI.Overlay.dialog id="dialog" open={true} title="Rows" width={240} phx-change="dialog_changed">
        <:content>{collection(assigns)}</:content>
      </UI.Overlay.dialog>
      """
    end

    def render(assigns), do: collection(assigns)

    defp collection(%{kind: :scroll} = assigns) do
      ~GPUI"""
      <scroll id="pane" title={assigns[:title]} scrollbar="always" class="flex flex-col w-[200px] h-[100px]">
        {for n <- 0..9, do: controls(n)}
      </scroll>
      """
    end

    defp collection(%{kind: :list}) do
      ~GPUI"""
      <UI.virtual_list id="pane" label="Rows" total_count={10} item_height={30} scrollbar="always" phx-change="selected" class="w-[200px] h-[100px]">
        {for n <- 0..9, do: UI.virtual_list_item(%{id: "row-#{n}", children: [controls(n)]})}
      </UI.virtual_list>
      """
    end

    defp collection(%{kind: :table}) do
      ~GPUI"""
      <UI.data_table id="pane" label="Rows" total_count={10} item_height={30} header_height={24} cell_padding={0} scrollbar="always" phx-change="selected" class="w-[200px] h-[124px]">
        {[UI.table_column(%{id: "name", label: "Name", width: 200}) | for(n <- 0..9, do: UI.table_row(%{id: "row-#{n}", children: [controls(n)]}))]}
      </UI.data_table>
      """
    end

    defp controls(n) do
      assigns = %{left: "left-#{n}", covered: "covered-#{n}"}

      ~GPUI"""
      <div class="flex justify-between w-[200px] h-[30px] shrink-0">
        <button id={assigns.left} class="w-[60px] h-[30px]" title="Left" phx-click="left">L</button>
        <button id={assigns.covered} class="w-[14px] h-[30px] p-0" title="Covered" phx-click="covered">C</button>
      </div>
      """
    end
  end

  for kind <- [:scroll, :list, :table] do
    test "the pointer on a scrollbar over a #{kind} is on nothing under it, but its wheel scrolls",
         %{ui: ui} do
      render(ui, CoveredView, kind: unquote(kind))
      settle(ui)
      top = bounds(ui, "covered-1").y

      hover(ui, "covered-1")
      advance(ui, 500)
      refute accessible(ui, role: :tooltip)
      # Beside the scrollbar the title shows as ever.
      hover(ui, "left-1")
      advance(ui, 500)
      assert %{name: "Left"} = accessible(ui, role: :tooltip)

      scroll(ui, "covered-1", delta: {0, -10})
      assert_in_delta bounds(ui, "covered-1").y, top - 10, 0.1

      # A press there pages; neither the control nor its row hears of it.
      click(ui, "covered-2")
      settle(ui)
      assert bounds(ui, "covered-3").y < top + 60 - 10
      refute_received {:gpui, ^ui, {:event, %{type: _type}}}
      click(ui, "left-4")
      assert_receive {:gpui, ^ui, {:event, %{event: "left"}}}
    end
  end

  defp tooltip(ui) do
    advance(ui, 500)
    accessible(ui, role: :tooltip)
  end

  for kind <- [:scroll, :list, :table] do
    @kind kind

    test "the pointer on the scrollbar of a #{kind} is still on what is around it", %{ui: ui} do
      render(ui, CoveredView, kind: @kind, around: :titled)
      settle(ui)
      hover(ui, "covered-1")
      assert %{name: "Panel"} = tooltip(ui)
    end

    test "a #{kind} shown while its panel is hovered stays under its own scrollbar", %{ui: ui} do
      render(ui, CoveredView, kind: @kind, around: :reveal)
      settle(ui)

      # From the panel onto the scrollbar, and resting there over some frames.
      hover(ui, "panel")
      settle(ui)
      top = bounds(ui, "covered-2").y

      for _frame <- 1..3 do
        hover(ui, "covered-1")
        settle(ui)
      end

      click(ui, "covered-2")
      settle(ui)
      assert bounds(ui, "covered-3").y < top + 30
      scroll(ui, "covered-4", delta: {0, 500})
      assert_in_delta bounds(ui, "covered-2").y, top, 0.1
    end

    test "the scrollbar of a #{kind} in a dialog pages it and presses nothing else", %{ui: ui} do
      render(ui, CoveredView, kind: @kind, around: :dialog)
      settle(ui)
      advance(ui, 500)
      # In the pane: the dialog itself settles on half points.
      place = fn id -> bounds(ui, id).y - bounds(ui, "pane").y end
      top = place.("covered-2")

      hover(ui, "covered-1")
      refute tooltip(ui)
      scroll(ui, "covered-1", delta: {0, -10})
      assert_in_delta place.("covered-2"), top - 10, 0.6
      click(ui, "covered-2")
      settle(ui)
      assert place.("covered-3") < top + 30 - 11
      refute_received {:gpui, ^ui, {:event, _event}}
    end

    test "a thumb of a #{kind} dragged off the scrollbar scrolls on and clicks nothing", %{ui: ui} do
      render(ui, CoveredView, kind: @kind)
      settle(ui)
      %{x: x, y: top} = bounds(ui, "covered-0")
      left = bounds(ui, "left-1")

      # Released over a control in the content.
      drag(ui, {x + 7, top + 10}, {left.x + 10, left.y + 10})
      settle(ui)
      moved = bounds(ui, "covered-4").y
      assert moved < top + 4 * 30
      refute_received {:gpui, ^ui, {:event, _event}}

      # Let go of: moving on scrolls no further, and the content takes clicks.
      hover(ui, "left-4")
      assert bounds(ui, "covered-4").y == moved
      assert %{name: "Left"} = tooltip(ui)
      click(ui, "left-4")
      assert_receive {:gpui, ^ui, {:event, %{event: "left"}}}
    end
  end

  test "a scroll's own title shows with the pointer on its scrollbar", %{ui: ui} do
    render(ui, CoveredView, kind: :scroll, title: "Papers")
    settle(ui)
    hover(ui, "covered-1")
    assert %{name: "Papers"} = tooltip(ui)
  end

  # A scroll in a titled row of another.
  defmodule NestedView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <scroll id="outer" scrollbar="always" class="flex flex-col w-[200px] h-[120px]">
        <div id="row" title="Row" class="w-[200px] h-[80px] shrink-0">
          <scroll id="inner" scrollbar="always" class={"flex flex-col h-[80px] w-[#{assigns.width}px]"}>
            {for n <- 0..9, do: control(n)}
          </scroll>
        </div>
        <div id="filler" class="w-[200px] h-[400px] shrink-0"></div>
      </scroll>
      """
    end

    defp control(n) do
      assigns = %{id: "covered-#{n}"}

      ~GPUI"""
      <div class="flex justify-end w-full h-[30px] shrink-0"><button id={assigns.id} class="w-[14px] h-[30px] p-0" title="Covered" phx-click="covered">C</button></div>
      """
    end
  end

  test "a scroll in a scroll: each scrollbar covers its own content only", %{ui: ui} do
    render(ui, NestedView, width: 120)
    settle(ui)
    top = bounds(ui, "covered-0").y
    row = bounds(ui, "row").y

    hover(ui, "covered-1")
    assert %{name: "Row"} = tooltip(ui)
    click(ui, "covered-1")
    settle(ui)
    paged = bounds(ui, "covered-0").y
    assert paged < top
    assert bounds(ui, "row").y == row

    # The outer one pages the outer one.
    click(ui, {193, 100})
    settle(ui)
    assert bounds(ui, "row").y < row
    assert_in_delta bounds(ui, "covered-0").y - bounds(ui, "row").y, paged - row, 0.1
    refute_received {:gpui, ^ui, {:event, _event}}
  end

  test "where two scrollbars lie on each other the outer one is on top", %{ui: ui} do
    render(ui, NestedView, width: 200)
    settle(ui)
    top = bounds(ui, "covered-0").y
    row = bounds(ui, "row").y

    hover(ui, "covered-1")
    refute tooltip(ui)

    # The wheel does there what it does beside them.
    scroll(ui, "row", delta: {0, -10})
    by = {bounds(ui, "covered-0").y - top, bounds(ui, "row").y - row}
    {top, row} = {bounds(ui, "covered-0").y, bounds(ui, "row").y}
    scroll(ui, "covered-1", delta: {0, -10})
    assert {bounds(ui, "covered-0").y - top, bounds(ui, "row").y - row} == by
    {top, row} = {bounds(ui, "covered-0").y, bounds(ui, "row").y}
    assert elem(by, 0) < 0

    # Below the outer thumb, which has come down to 37.
    click(ui, {193, 50})
    settle(ui)
    assert bounds(ui, "row").y < row
    assert_in_delta bounds(ui, "covered-0").y - bounds(ui, "row").y, top - row, 0.1
    refute_received {:gpui, ^ui, {:event, _event}}
  end

  test "a container rendered again after it was gone starts at the top", %{ui: ui} do
    render(ui, ListView, [])
    settle(ui)
    scroll(ui, "pane", delta: {0, -60})
    assert_in_delta bounds(ui, "row-0").y, -60, 0.1

    render(ui, ListView, show: false)
    settle(ui)
    render(ui, ListView, show: true)
    settle(ui)
    assert_in_delta bounds(ui, "row-0").y, 0, 0.1
  end

  test "a scroll container exposes its author id and role and respects explicit role overrides",
       %{ui: ui} do
    expected_role = default_scroll_role()

    render(ui, ListView, rows: 3)
    settle(ui)

    assert %{id: "pane", role: ^expected_role, children: children} = accessible(ui, "pane")
    assert Enum.any?(children, &match?(%{role: "text", name: "Row 0"}, &1))
    assert Enum.any?(children, &match?(%{role: "text", name: "Row 2"}, &1))

    render(ui, ListView, rows: 3, role: "list")
    settle(ui)

    assert %{id: "pane", role: "list", children: list_children} = accessible(ui, "pane")
    assert Enum.any?(list_children, &match?(%{role: "text", name: "Row 0"}, &1))
  end

  test "animated scroll containers keep their author id and explicit role", %{ui: ui} do
    for role <- [nil, "list"] do
      render(ui, ListView, rows: 3, role: role, motion: 1)
      settle(ui)
      advance(ui, 100)
      expected_role = role || default_scroll_role()

      assert %{id: "pane", role: ^expected_role, children: children} = accessible(ui, "pane")
      assert Enum.any?(children, &match?(%{role: "text", name: "Row 0"}, &1))
    end
  end

  test "a named scroll container does not repeat text its name already says", %{ui: ui} do
    for motion <- [0, 1], role <- [nil, "list"] do
      render(ui, ListView, rows: 3, label: "Row 0", motion: motion, role: role)
      settle(ui)
      advance(ui, 100)

      assert %{name: "Row 0", children: children} = accessible(ui, "pane")
      refute Enum.any?(children, &match?(%{role: "text", name: "Row 0"}, &1))
      assert Enum.any?(children, &match?(%{role: "text", name: "Row 1"}, &1))
    end
  end

  test "an anonymous scroll container exposes its role and controls without a synthetic id",
       %{ui: ui} do
    expected_role = default_scroll_role()

    render(ui, AnonymousScrollView, [])
    settle(ui)

    assert %{role: ^expected_role, children: children} =
             node = accessible(ui, role: expected_role)

    refute Map.has_key?(node, :id)
    assert Enum.any?(children, &match?(%{role: "text", name: "Notes"}, &1))
    assert Enum.any?(children, &match?(%{role: "button", id: "action", name: "Save"}, &1))
  end
end
