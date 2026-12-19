defmodule GPUI.Native.LayoutSyncE2ETest do
  # What the inspector reads right after `GPUI.Runtime.send_view/3` or
  # `GPUI.Stream.await_presented/3` returns is the frame that drew the change, not the one
  # before it (#33). Each round races the window's next frame, so many rounds are run.
  use ExUnit.Case, async: false

  alias GPUI.Inspector

  @moduletag :e2e
  @moduletag timeout: 180_000

  @rounds 50

  defmodule CameraView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col items-start w-full h-full p-[10px] gap-[6px] bg-[#202020]">
        <text id="status">{assigns.status}</text>
        <div :if={assigns.live} id="live-large" class="w-[96px] h-[54px] bg-[#3060a0]">
          <text>Live</text>
        </div>
        <div id="camera" class="flex">
          <img raster={GPUI.ResourceRef.new("camera", :raster)} label="Camera" />
        </div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_info({:camera_problem, problem}, assigns),
      do: {:noreply, %{assigns | live: false, status: "Camera #{problem}"}}

    def handle_info({:camera, _frame}, assigns),
      do: {:noreply, %{assigns | live: true, status: "Live"}}
  end

  defmodule CameraApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Layout Sync E2E #{System.unique_integer([:positive])}" do
           size(240, 200)
           root(CameraView, live: true, status: "Live")
         end
       ]}
    end
  end

  defmodule DialogView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[10px] gap-[6px] bg-[#202020]">
        <text id="ticks">Ticks: {assigns.ticks}</text>
        <GPUI.UI.Overlay.dialog id="ask-dialog" open={assigns.asking} title="Sure?" width={240} phx-change="ask_changed">
          <:content>
            <GPUI.UI.button id="ask-yes" label="Yes" phx-click="answered" />
          </:content>
        </GPUI.UI.Overlay.dialog>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("ask_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | asking: open}}

    def handle_event("answered", _event, assigns), do: {:noreply, %{assigns | asking: false}}

    @impl GPUI.View
    def handle_info(:ask, assigns), do: {:noreply, %{assigns | asking: true}}
    def handle_info(:answered, assigns), do: {:noreply, %{assigns | asking: false}}
    def handle_info(:tick, assigns), do: {:noreply, %{assigns | ticks: assigns.ticks + 1}}
  end

  defmodule DialogApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Layout Sync Dialog E2E #{System.unique_integer([:positive])}" do
           size(320, 240)
           root(DialogView, asking: false, ticks: 0)
         end
       ]}
    end
  end

  setup do
    runtime =
      start_supervised!({GPUI.Runtime, app: CameraApp, display: GPUI.Display.Native})

    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    # The first read turns layout recording on.
    assert [_live] = Inspector.find(runtime, "#live-large")
    %{runtime: runtime, window_id: window_id}
  end

  test "find, layout and aria_snapshot right after send_view see what the view rendered",
       %{runtime: runtime, window_id: window_id} do
    misses =
      Enum.flat_map(1..@rounds, fn round ->
        {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:camera_problem, :blocked})
        hidden = Inspector.find(runtime, "#live-large")
        status = text(runtime, "status")

        {:ok, _snapshot} =
          GPUI.Runtime.send_view(runtime, window_id, {:camera, %{width: 960, height: 540}})

        shown = Inspector.find(runtime, "#live-large")
        aria = Inspector.aria_snapshot(runtime).snapshot

        [
          hidden != [] && {round, :still_shown},
          status != "Camera blocked" && {round, {:status, status}},
          shown == [] && {round, :not_shown},
          not String.contains?(aria, "Live") && {round, :aria}
        ]
        |> Enum.filter(& &1)
      end)

    assert misses == [], "#{length(misses)} stale reads in #{@rounds} rounds: #{inspect(misses)}"
  end

  test "right after await_presented, the window's last complete frame is one that drew it",
       %{runtime: runtime, window_id: window_id} do
    {:ok, camera} =
      GPUI.Runtime.stream_resource(runtime, "camera", format: :bgra, width: 64, height: 48)

    # An image without a size takes its frame's: each frame here has a size of its own.
    misses =
      Enum.flat_map(1..@rounds, fn round ->
        {width, height} = if rem(round, 2) == 0, do: {64, 48}, else: {32, 24}
        frame = :binary.copy(<<40, 80, 160, 255>>, width * height)
        {:ok, seq} = GPUI.Stream.push(camera, frame, width: width, height: height)
        :ok = GPUI.Stream.await_presented(camera, seq)

        # The display's layout as it stands (no waiting), then the inspector's.
        {:ok, %{elements: elements}} = GPUI.Runtime.inspect_layout(runtime, window_id)
        drawn = for %{id: "camera"} = element <- elements, do: {element.width, element.height}

        found =
          for element <- Inspector.find(runtime, "#camera"), do: {element.width, element.height}

        if drawn == [{width / 1, height / 1}] and found == drawn,
          do: [],
          else: [{round, {width, height}, drawn, found}]
      end)

    assert misses == [], "#{length(misses)} stale reads in #{@rounds} rounds: #{inspect(misses)}"
  end

  test "while the view changes without pause, each read pairs a frame with the tree it drew",
       %{runtime: runtime, window_id: window_id} do
    changer =
      Task.async(fn ->
        Enum.reduce_while(Stream.cycle([:on, :off]), 0, fn on?, sent ->
          message =
            if on? == :on, do: {:camera, %{}}, else: {:camera_problem, :blocked}

          {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, message)

          receive do
            :stop -> {:halt, sent + 1}
          after
            1 -> {:cont, sent + 1}
          end
        end)
      end)

    # Matched to a tree it didn't draw, the image (laid out without an id) would take
    # another node's name and role, and the live view another element's bounds.
    misses =
      Enum.flat_map(1..@rounds, fn round ->
        elements = Inspector.layout(runtime).elements
        images = for %{tag: "img"} = element <- elements, do: element[:name]
        lives = for %{id: "live-large"} = element <- elements, do: {element.width, element.height}

        if images == ["Camera"] and lives in [[], [{96.0, 54.0}]],
          do: [],
          else: [{round, images, lives}]
      end)

    send(changer.pid, :stop)
    assert Task.await(changer) > @rounds
    assert misses == [], "#{length(misses)} mismatched reads in #{@rounds}: #{inspect(misses)}"
  end

  test "after a dialog closes, its content leaves the layout and reads still get exact pairs" do
    runtime =
      start_supervised!({GPUI.Runtime, app: DialogApp, display: GPUI.Display.Native},
        id: :dialog_runtime
      )

    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :ask)
    assert %{found: [_yes]} = Inspector.wait_for(runtime, "#ask-yes")
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :answered)
    assert %{gone: true} = Inspector.wait_for(runtime, "#ask-yes", gone: true)

    ticker =
      Task.async(fn ->
        Enum.reduce_while(Stream.cycle([:tick]), 0, fn :tick, sent ->
          {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :tick)

          receive do
            :stop -> {:halt, sent + 1}
          after
            1 -> {:cont, sent + 1}
          end
        end)
      end)

    # Each read is a frame paired with the tree it drew (the display names it), and the
    # closed dialog's content is no part of it.
    misses =
      Enum.flat_map(1..@rounds, fn round ->
        stale = for %{id: "ask-yes"} <- Inspector.layout(runtime).elements, do: :stale
        {:ok, layout} = GPUI.Runtime.inspect_layout(runtime, window_id)
        named = layout.generation > 0 and is_map(layout.tree)
        if stale == [] and named, do: [], else: [{round, stale, layout.generation}]
      end)

    send(ticker.pid, :stop)
    assert Task.await(ticker) > @rounds
    assert misses == [], "#{length(misses)} bad reads in #{@rounds}: #{inspect(misses)}"
  end

  test "the display keeps earlier trees of a window only once its layout has been read" do
    runtime =
      start_supervised!({GPUI.Runtime, app: DialogApp, display: GPUI.Display.Native},
        id: :retention_runtime
      )

    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    display = :sys.get_state(runtime).display
    kept = fn -> length(:sys.get_state(display).trees[window_id]) end
    tick = fn -> {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :tick) end

    # An app nobody inspects: the latest tree alone.
    for _tick <- 1..20, do: tick.()
    assert kept.() == 1

    # Once a layout has been read: the trees since the one it drew.
    assert %{elements: [_ | _]} = Inspector.layout(runtime)
    for _tick <- 1..20, do: tick.()
    assert kept.() > 1
  end

  defp text(runtime, id) do
    [element] = Inspector.find(runtime, test_id: id)
    element[:text] || element[:name]
  end
end
