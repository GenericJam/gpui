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
            event: "scrolled"
          },
          assigns
        )

      ~GPUI"""
      <div class="flex flex-col w-full h-full">
        <scroll
          :if={assigns.show}
          id="pane"
          class="flex flex-col w-[200px] h-[100px]"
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
end
