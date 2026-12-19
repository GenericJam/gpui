defmodule GPUI.UI.PanZoomTest do
  use ExUnit.Case, async: true

  import GPUI.Template, only: [sigil_GPUI: 2]

  alias GPUI.{Element, UI}

  defp options(extra \\ %{}) do
    Map.merge(
      %{
        id: "page",
        label: "Scanned page",
        content_width: 612,
        content_height: 792,
        "phx-change": "view",
        children: [%Element{type: :img}]
      },
      extra
    )
  end

  test "a template builds a controlled viewport around its content" do
    assert %Element{type: :ui_pan_zoom, attrs: attrs, children: [%Element{type: :div}]} =
             ~GPUI"""
             <UI.pan_zoom id="page" label="Scanned page" content_width={612}
               content_height={792} pan_x={12} scale={2.5} fit="width" fit_padding={16}
               phx-change="view">
               <div class="w-full h-full" />
             </UI.pan_zoom>
             """

    assert attrs[:pan_x] == 12
    assert attrs[:pan_y] == 0.0
    assert attrs[:scale] == 2.5
    assert attrs[:min_scale] == 0.25
    assert attrs[:max_scale] == 10.0
    assert attrs[:fit] == "width"
    assert attrs[:fit_padding] == 16
    assert attrs[:"phx-change"] == "view"
  end

  test "the fitted view is the default" do
    attrs = UI.pan_zoom(options()).attrs
    assert {attrs[:pan_x], attrs[:pan_y], attrs[:scale]} == {0.0, 0.0, 1.0}
    assert attrs[:fit] == "contain"
    assert attrs[:fit_padding] == 0.0
  end

  test "rejects geometry, views and children it cannot show" do
    for extra <- [
          %{content_width: 0},
          %{content_height: -5},
          %{scale: 0},
          %{min_scale: 2, scale: 1},
          %{max_scale: 0.5},
          %{fit: "cover"},
          %{fit_padding: -1},
          %{children: []},
          %{children: [%Element{type: :img}, %Element{type: :img}]}
        ] do
      assert_raise ArgumentError, fn -> UI.pan_zoom(options(extra)) end
    end
  end

  test "needs the content's size, a label and a change event" do
    for key <- [:content_width, :content_height, :label, :"phx-change"] do
      assert_raise ArgumentError, fn -> UI.pan_zoom(Map.delete(options(), key)) end
    end
  end
end
