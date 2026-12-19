defmodule GPUI.Inspector.FrameSyncTest do
  use GPUI.Test, async: true

  alias GPUI.Inspector
  alias GPUI.Inspector.Recorder

  # Plays a renderer whose window draws the tree it was given on its next frame (the one
  # `await_frame` waits for), as the native display's does: its layout is that of the
  # last frame drawn, which can be a tree behind the display's. Laid-out elements carry no
  # id (as native text runs and images don't): the inspector takes it from the tree node at
  # their position. After `stop_drawing/1` it is a window the system stopped drawing
  # (minimized): no frame comes (it says so after the wait it is given, or 200 ms, to keep
  # the tests short). `after_next_frame/3` has the application send its view a message
  # right after the next frame, as an app whose pictures arrive just then does.
  defmodule NextFrameDisplay do
    @behaviour GPUI.Display

    # Where each element with an id is laid out, `{y, width}`; others are 1×1 at the top.
    @places %{"live" => {0.0, 96.0}, "first" => {100.0, 10.0}, "second" => {200.0, 20.0}}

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

    def after_next_frame(display, runtime, message),
      do: Agent.update(display, &Map.put(&1, :after_frame, {:once, runtime, message}))

    # The application changes its view right after every frame, forever.
    def keep_changing(display, runtime),
      do: Agent.update(display, &Map.put(&1, :after_frame, {:every, runtime, :toggle}))

    # Real input the window got, for the recorder.
    def receive_input(display, input),
      do:
        Agent.update(
          display,
          &Map.update(&1, :inputs, [input], fn inputs -> inputs ++ [input] end)
        )

    # A window opens showing its first tree.
    @impl GPUI.Display
    def sync(display, snapshot) do
      :ok = GPUI.Test.Display.sync(display, snapshot)
      Agent.update(display, &Map.merge(%{drawn: snapshot, frame: 1}, &1))
    end

    @impl GPUI.Display
    def await_frame(display, window_id, timeout) do
      %{drawn: drawn, snapshots: [latest | _earlier]} = state = Agent.get(display, & &1)

      cond do
        drawn == latest ->
          :ok

        state[:stopped] ->
          Process.sleep(min(timeout, 200))
          {:error, :timeout}

        true ->
          Agent.update(display, &%{&1 | drawn: latest, frame: &1.frame + 1})
          after_frame(display, window_id, Map.get(state, :after_frame))
      end
    end

    defp after_frame(_display, _window_id, nil), do: :ok

    defp after_frame(display, window_id, {times, runtime, message}) do
      if times == :once, do: Agent.update(display, &Map.delete(&1, :after_frame))
      {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, message)
      :ok
    end

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      %{drawn: drawn, frame: frame} = Agent.get(display, & &1)
      {:ok, layout(window_id, drawn, frame)}
    end

    @impl GPUI.Display
    def observe_input(_display, :start), do: {:ok, []}

    def observe_input(display, _drain_or_stop),
      do:
        Agent.get_and_update(
          display,
          &{{:ok, Map.get(&1, :inputs, [])}, Map.put(&1, :inputs, [])}
        )

    # The layout of a window showing `snapshot`'s tree, numbered as the native renderer
    # numbers it (pre-order, every element and bare text counting one).
    def layout(window_id, %{windows: [%{root: %{tree: tree}}]}, frame) do
      {elements, _next} = laid_out(tree, 0)

      %{
        window_id: window_id,
        frame: frame,
        newly_enabled: false,
        width: 200.0,
        height: 300.0,
        elements: elements
      }
    end

    defp laid_out(%{type: type, attrs: attrs, children: children}, index) do
      {elements, next} = Enum.flat_map_reduce(children, index + 1, &laid_out/2)
      {[element(type, attrs, index) | elements], next}
    end

    defp laid_out(_text, index), do: {[], index + 1}

    defp element(type, attrs, index) do
      {y, width} = Map.get(@places, attrs[:id], {0.0, 1.0})

      %{
        id: nil,
        index: index,
        tag: Atom.to_string(type),
        x: 0.0,
        y: y,
        width: width,
        height: if(width > 1.0, do: 20.0, else: 1.0),
        order: index,
        features: [],
        role: nil,
        label: nil,
        text: nil
      }
    end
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
      do: {:ok, NextFrameDisplay.layout(window_id, GPUI.Test.Display.latest_snapshot(display), 1)}
  end

  defmodule CameraView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <div :if={assigns.live} id="live" class="w-[96px] h-[54px]" />
        <div id="first" class="w-[10px] h-[20px]" />
        <div id="second" class="w-[20px] h-[20px]" />
      </div>
      """
    end

    @impl GPUI.View
    def handle_info(:blocked, assigns), do: {:noreply, %{assigns | live: false}}
    def handle_info(:camera, assigns), do: {:noreply, %{assigns | live: true}}
    def handle_info(:toggle, assigns), do: {:noreply, %{assigns | live: not assigns.live}}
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

  defp start!(display \\ NextFrameDisplay) do
    name = :"frame_sync_display_#{System.unique_integer([:positive])}"
    runtime = start_runtime!(CameraApp, display: display, display_opts: [name: name])
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    {runtime, name, window_id}
  end

  defp widths(runtime),
    do: for(id <- ~w(live first second), into: %{}, do: {id, width(runtime, id)})

  defp width(runtime, id) do
    case Inspector.find(runtime, test_id: id) do
      [] -> nil
      [%{width: width}] -> width
    end
  end

  test "find and layout right after send_view see what it rendered, before the window drew it" do
    {runtime, _display, window_id} = start!()
    assert [%{id: "live"}] = Inspector.find(runtime, "#live")

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    assert Inspector.find(runtime, "#live") == []
    refute Enum.any?(Inspector.layout(runtime).elements, &(&1[:id] == "live"))

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :camera)
    assert [%{id: "live", width: 96.0}] = Inspector.find(runtime, "#live")
  end

  test "a tree that changes while a read waits for its frame is read again, ids where they are" do
    {runtime, display, window_id} = start!()
    assert widths(runtime) == %{"live" => 96.0, "first" => 10.0, "second" => 20.0}

    # The live view goes, and comes back right after the frame drawing that, the one the
    # read waits for: that frame's layout is of the tree without it, every position after
    # it one off in the tree with it.
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    NextFrameDisplay.after_next_frame(display, runtime, :camera)
    assert widths(runtime) == %{"live" => 96.0, "first" => 10.0, "second" => 20.0}

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    NextFrameDisplay.after_next_frame(display, runtime, :camera)

    assert %{children: [%{children: [live, first, second]}]} = Inspector.tree(runtime, all: true)

    assert [%{id: "live", bounds: %{width: 96.0}}, %{id: "first", bounds: %{width: 10.0}}] =
             [live, first]

    assert %{id: "second", bounds: %{width: 20.0}} = second
  end

  test "a tree that changes during every read until the timeout is an error, not a guess" do
    {runtime, display, window_id} = start!()
    assert [%{id: "first"}] = Inspector.find(runtime, "#first")

    NextFrameDisplay.keep_changing(display, runtime)
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, "first", %{visible: true}, timeout: 200)
      end

    assert error.message =~ "window #{window_id}'s tree changed while each read of its layout"
    assert error.message =~ "for 200ms"
  end

  test "the recorder resolves input against the tree the frame it hit drew" do
    {runtime, display, window_id} = start!()

    # The display took a tree it hasn't drawn yet when recording starts.
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    {:ok, recorder} = Recorder.start(runtime)

    {:ok, %{frame: frame}} = GPUI.Runtime.inspect_layout(runtime, window_id)

    for kind <- ~w(down up) do
      NextFrameDisplay.receive_input(display, %{
        window_id: window_id,
        kind: kind,
        x: 5.0,
        y: 105.0,
        button: "left",
        clicks: 1,
        modifiers: [],
        frame: frame
      })
    end

    assert %{steps: [%{"cmd" => "click", "args" => %{"target" => "first"}}]} =
             Recorder.stop(recorder)
  end

  test "a window that stopped drawing fails a read once its timeout passes, not reading the frame before" do
    {runtime, display, window_id} = start!()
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
    {runtime, display, window_id} = start!()
    assert [%{id: "live"}] = Inspector.find(runtime, "#live")

    NextFrameDisplay.stop_drawing(display)
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)

    error = assert_raise ArgumentError, fn -> Inspector.tree(runtime) end
    assert error.message =~ "window #{window_id} hadn't drawn its latest change"
  end

  test "tree of a display without layout is the rendered tree alone" do
    runtime = start_runtime!(CameraApp)

    assert %{tag: :viewport, children: [%{children: [%{id: "live"} = live | _rest]}]} =
             Inspector.tree(runtime, all: true)

    refute Map.has_key?(live, :bounds)
  end

  test "a display without frame barriers is read as its layout stands" do
    {runtime, _display, window_id} = start!(StillDisplay)

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :blocked)
    assert Inspector.find(runtime, "#live") == []
  end
end
