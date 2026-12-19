defmodule GPUI.Inspector.FrameSyncTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector

  # Plays a renderer whose window draws the tree it was given on its next frame (the one
  # `await_frame` waits for), as the native display's does: its layout is that of the
  # last frame drawn, which can be a tree behind the display's. After `stop_drawing/1` it
  # is a window the system stopped drawing (minimized): no frame comes (it says so after
  # the wait it is given, or 200 ms, to keep the tests short).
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

    def stop_drawing(display), do: Agent.update(display, &Map.put(&1, :stopped, true))

    # A window opens showing its first tree.
    @impl GPUI.Display
    def sync(display, snapshot) do
      :ok = GPUI.Test.Display.sync(display, snapshot)
      Agent.update(display, &Map.put_new(&1, :drawn, snapshot))
    end

    @impl GPUI.Display
    def await_frame(display, _window_id, timeout) do
      %{drawn: drawn, snapshots: [latest | _earlier]} = state = Agent.get(display, & &1)

      cond do
        drawn == latest ->
          :ok

        state[:stopped] ->
          Process.sleep(min(timeout, 200))
          {:error, :timeout}

        true ->
          Agent.update(display, &Map.put(&1, :drawn, latest))
      end
    end

    @impl GPUI.Display
    def inspect_layout(display, window_id),
      do: {:ok, layout(window_id, Agent.get(display, & &1.drawn))}

    # The layout of a window showing `snapshot`'s tree.
    def layout(window_id, %{windows: [%{root: %{tree: tree}}]}) do
      %{
        window_id: window_id,
        frame: System.unique_integer([:positive, :monotonic]),
        newly_enabled: false,
        width: 200.0,
        height: 100.0,
        elements: if(has_id?(tree, "live"), do: [live()], else: [])
      }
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

  # A display without frame barriers: the layout of its latest tree, as it stands.
  defmodule StillDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    defdelegate start_link(opts), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate sync(display, snapshot), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display

    @impl GPUI.Display
    def inspect_layout(display, window_id),
      do: {:ok, NextFrameDisplay.layout(window_id, GPUI.Test.Display.latest_snapshot(display))}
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

  test "a window that stopped drawing fails a read once its timeout passes, not reading the frame before" do
    display = :"frame_sync_display_#{System.unique_integer([:positive])}"

    runtime =
      start_runtime!(CameraApp, display: NextFrameDisplay, display_opts: [name: display])

    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    assert [%{id: "live"}] = Inspector.find(runtime, "#live")

    # Minimized: the window keeps its last frame, which reads as before while the
    # application changes nothing.
    NextFrameDisplay.stop_drawing(display)
    assert [%{id: "live"}] = Inspector.find(runtime, "#live")

    # Its next change isn't drawn: what the window shows would be the frame before.
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    started = System.monotonic_time(:millisecond)

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "live", %{hidden: true}, timeout: 100)
      end

    assert (System.monotonic_time(:millisecond) - started) in 100..1_000

    assert error.message =~
             "window #{window_id} hadn't drawn its latest change when the 100ms timeout ran out"
  end

  test "tree of a window that stopped drawing raises too, rather than leaving bounds out" do
    display = :"frame_sync_display_#{System.unique_integer([:positive])}"

    runtime =
      start_runtime!(CameraApp, display: NextFrameDisplay, display_opts: [name: display])

    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    assert [%{id: "live"}] = Inspector.find(runtime, "#live")

    NextFrameDisplay.stop_drawing(display)
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)

    error = assert_raise ArgumentError, fn -> Inspector.tree(runtime) end
    assert error.message =~ "window #{window_id} hadn't drawn its latest change"
  end

  test "tree of a display without layout is the rendered tree alone" do
    runtime = start_runtime!(CameraApp)

    assert %{tag: :viewport, children: [%{children: [%{id: "live"} = live]}]} =
             Inspector.tree(runtime, all: true)

    refute Map.has_key?(live, :bounds)
  end

  test "a display without frame barriers is read as its layout stands" do
    runtime = start_runtime!(CameraApp, display: StillDisplay)
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    assert Inspector.find(runtime, "#live") == []
  end
end
