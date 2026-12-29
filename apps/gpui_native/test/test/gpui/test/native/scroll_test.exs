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
          class="flex flex-col w-[200px] h-[100px]"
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
