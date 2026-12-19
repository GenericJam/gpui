GPUI.TestSupport.Examples.load!(:component_gallery)

defmodule GPUI.Native.InspectorSidebarE2ETest do
  # A sidebar draws its groups in a list of its own, only those in or near its view (#74):
  # the sidebar is a scrollable area, and an item in a group it doesn't draw is scrolled to
  # before an action or `scroll_to` on it.
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 90_000

  setup context do
    Application.put_env(:gpui, :inspect, true)
    on_exit(fn -> Application.delete_env(:gpui, :inspect) end)
    Desktop.setup(context, [])
  end

  test "the gallery's sidebar: scrollable, its undrawn items clicked and scrolled to",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: Examples.ComponentGallery.App)
    Inspector.settle(runtime)

    # The sidebar records itself as a scrollable area, with its drawn groups and items.
    assert [%{tag: "ui_sidebar", features: features, scroll: %{offset: [_, +0.0], max: [_, max]}}] =
             Inspector.find(runtime, test_id: "gallery-sidebar")

    assert "scroll" in features
    assert max > 0
    assert [%{tag: "ui_sidebar_group"}] = Inspector.find(runtime, test_id: "group-components")
    assert [%{role: "button", visible: true}] = Inspector.find(runtime, test_id: "story-tabs")

    # The Collections group is far below the default window's sidebar: not drawn.
    assert Inspector.find(runtime, test_id: "story-tree") == []
    assert Inspector.find(runtime, test_id: "group-collections") == []

    # An action on an item it doesn't draw scrolls the sidebar to its group first.
    Inspector.click(runtime, "story-tree")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:story], equals: "tree")

    assert [%{visible: true, role: "button", name: "Tree"}] =
             Inspector.find(runtime, test_id: "story-tree")

    # Back at the top, the last story is reached by scroll_to, by its role and name too.
    Inspector.scroll(runtime, "gallery-sidebar", {0, -10_000})
    assert Inspector.find(runtime, test_id: "story-pan_zoom") == []

    assert %{
             visible: true,
             scrolled: %{target: "ui_sidebar #gallery-sidebar", offset: [_, at], max: [_, max]}
           } = Inspector.scroll_to(runtime, "story-pan_zoom")

    # Where the sidebar shows it: as far down as its groups go, not past them.
    assert at > 0 and at <= max

    Inspector.scroll(runtime, "gallery-sidebar", {0, -10_000})
    Inspector.click(runtime, role: "button", name: "Pan and zoom", exact: true)
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:story], equals: "pan_zoom")

    # The wheel over the sidebar reports where it took it.
    Inspector.scroll(runtime, "gallery-sidebar", {0, -10_000})

    assert %{scrolled: %{target: "ui_sidebar #gallery-sidebar", moved: [_, 100.0]}} =
             Inspector.scroll(runtime, "gallery-sidebar", {0, 100})
  end
end
