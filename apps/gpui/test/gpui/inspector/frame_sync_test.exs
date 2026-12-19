defmodule GPUI.Inspector.FrameSyncTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector

  # Plays a renderer whose window draws the tree it was given on its next frame (the one
  # `await_frame` waits for), as the native display's does: its layout is that of the
  # last frame drawn, which can be a tree behind the display's.
  defmodule NextFrameDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    defdelegate start_link(opts), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    # A window opens showing its first tree.
    @impl GPUI.Display
    def sync(display, snapshot) do
      :ok = GPUI.Test.Display.sync(display, snapshot)
      Agent.update(display, &Map.put_new(&1, :drawn, snapshot))
    end

    @impl GPUI.Display
    def await_frame(display, _window_id, _timeout),
      do: Agent.update(display, &Map.put(&1, :drawn, hd(&1.snapshots)))

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      %{windows: [%{root: %{tree: tree}}]} = Agent.get(display, & &1.drawn)

      {:ok,
       %{
         window_id: window_id,
         frame: System.unique_integer([:positive, :monotonic]),
         newly_enabled: false,
         width: 200.0,
         height: 100.0,
         elements: if(has_id?(tree, "live"), do: [live()], else: [])
       }}
    end

    defp has_id?(%{attrs: attrs, children: children}, id),
      do: attrs[:id] == id or Enum.any?(children, &has_id?(&1, id))

    defp has_id?(_text, _id), do: false

    defp live,
      do: %{
        id: "live",
        index: 1,
        tag: "div",
        x: 0.0,
        y: 0.0,
        width: 96.0,
        height: 54.0,
        order: 0,
        features: [],
        role: nil,
        label: nil,
        text: nil
      }
  end

  defmodule CameraView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <div :if={assigns.live} id="live" class="w-[96px] h-[54px]" />
      </div>
      """
    end

    @impl GPUI.View
    def handle_info(:blocked, assigns), do: {:noreply, %{assigns | live: false}}
    def handle_info(:camera, assigns), do: {:noreply, %{assigns | live: true}}
  end

  defmodule CameraApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Camera" do
           root(CameraView, live: true)
         end
       ]}
    end
  end

  test "find and layout right after send_view see what it rendered, before the window drew it" do
    runtime = start_runtime!(CameraApp, display: NextFrameDisplay)
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    assert [%{id: "live"}] = Inspector.find(runtime, "#live")

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    assert Inspector.find(runtime, "#live") == []
    assert Inspector.layout(runtime).elements == []

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :camera)
    assert [%{id: "live", width: 96.0}] = Inspector.find(runtime, "#live")
  end
end
