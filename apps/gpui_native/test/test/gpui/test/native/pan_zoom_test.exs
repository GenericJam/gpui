defmodule GPUI.Test.Native.PanZoomTest do
  use GPUI.Test, native: [size: {400, 240}]

  defmodule PageView do
    use GPUI.View

    def render(assigns) do
      ~GPUI"""
      <GPUI.UI.pan_zoom id="page" label="Page" content_width={160} content_height={80}
        class="w-full h-full" fit={Map.get(assigns, :fit, "none")}
        fit_padding={Map.get(assigns, :padding, 0)}
        pan_x={Map.get(assigns, :x, 0.0)} pan_y={Map.get(assigns, :y, 0.0)}
        scale={Map.get(assigns, :scale, 1.0)} phx-change="view">
        <div id="content" class="w-full h-full bg-[#8250df]" />
      </GPUI.UI.pan_zoom>
      """
    end
  end

  test "fit modes size and place the fitted content", %{ui: ui} do
    render(ui, PageView, %{fit: "none"})
    assert %{x: 120.0, y: 80.0, width: 160.0, height: 80.0} = bounds(ui, "content")
    # Contained: 2.5 times its size fills the width and is centred vertically.
    render(ui, PageView, %{fit: "contain"})
    assert %{x: +0.0, y: 20.0, width: 400.0, height: 200.0} = bounds(ui, "content")
    render(ui, PageView, %{fit: "contain", padding: 20})
    assert %{x: 20.0, y: 30.0, width: 360.0, height: 180.0} = bounds(ui, "content")
    render(ui, PageView, %{fit: "scale_down"})
    assert %{x: 120.0, y: 80.0, width: 160.0, height: 80.0} = bounds(ui, "content")
    # Follows the viewport: resized, the content is fitted again.
    render(ui, PageView, %{fit: "contain"})
    resize(ui, {200, 300})
    settle(ui)
    assert %{x: +0.0, y: 100.0, width: 200.0, height: 100.0} = bounds(ui, "content")
  end

  test "the wheel pans and a view keeping the change keeps the content there", %{ui: ui} do
    render(ui, PageView, %{})
    scroll(ui, "page", delta: {15, -20})
    assert_receive {:gpui, ^ui, {:event, %{event: "view", value: [15.0, -20.0, 1.0, 1.0]}}}
    assert %{x: 135.0, y: 60.0} = bounds(ui, "content")
    render(ui, PageView, %{x: 15.0, y: -20.0})
    assert %{x: 135.0, y: 60.0} = bounds(ui, "content")
  end

  test "a view that doesn't keep the change takes the content back", %{ui: ui} do
    render(ui, PageView, %{})
    scroll(ui, "page", delta: {30, 0})
    assert_receive {:gpui, ^ui, {:event, %{event: "view", value: [30.0, +0.0, 1.0, 1.0]}}}
    render(ui, PageView, %{})
    assert %{x: 120.0, y: 80.0} = bounds(ui, "content")
  end

  test "the view moves and zooms the content", %{ui: ui} do
    render(ui, PageView, %{x: -20.0, y: 10.0, scale: 2.0})
    assert %{x: 20.0, y: 50.0, width: 320.0, height: 160.0} = bounds(ui, "content")
    refute_receive {:gpui, ^ui, {:event, %{event: "view"}}}, 10
    render(ui, PageView, %{})
    assert %{x: 120.0, y: 80.0, width: 160.0, height: 80.0} = bounds(ui, "content")
  end

  test "dragging pans; a press that barely moves doesn't", %{ui: ui} do
    render(ui, PageView, %{})
    drag(ui, {200, 120}, {202, 121})
    refute_receive {:gpui, ^ui, {:event, %{event: "view"}}}, 10
    drag(ui, {200, 120}, {240, 150})
    assert [x, y, 1.0, 1.0] = last_view(ui)
    assert_in_delta x, 40, 0.01
    assert_in_delta y, 30, 0.01
    assert %{x: left, y: top} = bounds(ui, "content")
    assert_in_delta left, 160, 0.01
    assert_in_delta top, 110, 0.01
  end

  # The view a gesture sent last: each move sends one.
  defp last_view(ui, last \\ nil) do
    receive do
      {:gpui, ^ui, {:event, %{event: "view", value: value}}} -> last_view(ui, value)
    after
      50 -> last || flunk("no view change was sent")
    end
  end

  test "reports the zoom to assistive technology", %{ui: ui} do
    render(ui, PageView, %{fit: "contain", scale: 1.5})
    assert aria_snapshot(ui) =~ ~s(group "Page": 375%)
  end
end
