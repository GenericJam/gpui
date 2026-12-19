defmodule Examples.ComponentGallery.Stories.PanZoom do
  @behaviour Examples.ComponentGallery.Story
  import GPUI.Template, only: [sigil_GPUI: 2]
  alias Examples.ComponentGallery.Components

  @fitted %{pan_x: 0.0, pan_y: 0.0, scale: 1.0}

  @impl true
  def metadata,
    do: %{
      id: "pan_zoom",
      group: "Collections",
      title: "Pan and zoom",
      description: "A scanned page to pan, pinch, Ctrl/Cmd + wheel and double-click."
    }

  @impl true
  def initial_state, do: Map.put(@fitted, :zoom, nil)

  @impl true
  def render_story(state) do
    assigns = Map.put(state, :zoom_label, zoom_label(state.zoom))

    viewer = ~GPUI"""
    <div class="flex flex-col grow min-h-0 gap-2">
      <div class="flex items-center gap-2">
        <GPUI.UI.button id="gallery-pan-zoom-fit" label="Fit" size="sm" phx-click="story:pan_zoom:fit" />
        <text id="gallery-pan-zoom-level" class="text-sm text-slate-600">Zoom {assigns.zoom_label}</text>
      </div>
      <GPUI.UI.pan_zoom id="gallery-pan-zoom" label="Scanned receipt" class="grow bg-slate-200 rounded-md"
        content_width={612} content_height={792} fit_padding={16}
        pan_x={assigns.pan_x} pan_y={assigns.pan_y} scale={assigns.scale}
        phx-change="story:pan_zoom:view">
        <div class="flex flex-col w-full h-full gap-[18px] p-[48px] bg-white text-slate-900">
          <text class="text-[28px] font-semibold">Hardware Store</text>
          <text class="text-[16px] text-slate-500">12 March · Receipt 00412</text>
          <div class="flex justify-between text-[18px]"><text>Wood screws ×200</text><text>14.90</text></div>
          <div class="flex justify-between text-[18px]"><text>Drill bits, 6 pcs</text><text>22.50</text></div>
          <div class="flex justify-between text-[18px]"><text>Wall plugs</text><text>4.20</text></div>
          <div class="flex justify-between text-[22px] font-semibold"><text>Total</text><text>41.60</text></div>
          <text class="text-[9px] text-slate-500">VAT included. Zoom in to read the small print.</text>
        </div>
      </GPUI.UI.pan_zoom>
    </div>
    """

    Components.collection_canvas("receipt-00412.pdf", viewer, "w-[620px]")
  end

  @impl true
  def story_event("view", %{value: [pan_x, pan_y, scale, zoom]}, state),
    do: {:noreply, %{state | pan_x: pan_x, pan_y: pan_y, scale: scale, zoom: zoom}}

  def story_event("fit", _event, state), do: {:noreply, Map.merge(state, initial_state())}

  defp zoom_label(nil), do: "fitted"
  defp zoom_label(zoom), do: "#{round(zoom * 100)}%"
end
