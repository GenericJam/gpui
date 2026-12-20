defmodule GPUI.Native.MacOSDesktopInputE2ETest do
  # Real OS input regression tests for the macOS desktop driver:
  # - recovering activation and z-order when another OS process is frontmost and covering
  #   the target window (as happens mid-suite after a child visible BEAM process takes
  #   focus and exits, leaving another desktop app active);
  # - reporting stable logical AX frame and content bounds during macOS's window-open
  #   spring animation so clicks near the top edge and drag-move checks stay accurate;
  # - raising a covered window in the same process above its sibling before clicking;
  # - preserving CGWindowList front-to-back order (and AX rank disambiguation) when two
  #   overlapping windows share an identical title and the older window is raised.
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Runtime.Update
  alias GPUI.TestSupport.Desktop
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]
  import HeadlessProcess, only: [request!: 2, request!: 3]

  @moduletag :e2e
  @moduletag :tmp_dir
  @moduletag timeout: 60_000
  @moduletag skip: not match?({:unix, :darwin}, :os.type()) && "macOS desktop driver only"

  setup context do
    Desktop.setup(context, [])
  end

  defmodule ScrollClickView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      first = min(assigns.range.first, assigns.total_count)
      last = assigns.range.last |> max(first) |> min(assigns.total_count)

      items =
        if first < last do
          Enum.map(first..(last - 1), &item/1)
        else
          []
        end

      ~GPUI"""
      <div class="flex flex-col w-[420px] h-[420px] bg-slate-900 text-white">
        <button id="top-edge" class="w-full h-[32px] bg-blue-700 text-white" phx-click="top_clicked">
          <text>Top Edge ({assigns.top_clicks})</text>
        </button>
        <UI.virtual_list
          id="input-list"
          label="Input list"
          selected={assigns.selected}
          selected_index={assigns.selected_index}
          reveal={assigns.reveal}
          reveal_index={assigns.reveal_index}
          total_count={assigns.total_count}
          offset={first}
          overscan={10}
          item_height={40}
          phx-change="item_selected"
          phx-range="list_range"
          class="h-[388px]"
        >
          {items}
        </UI.virtual_list>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("top_clicked", _event, assigns),
      do: {:noreply, %{assigns | top_clicks: assigns.top_clicks + 1}}

    def handle_event("list_range", %{value: range}, assigns),
      do: {:noreply, %{assigns | range: range}}

    def handle_event("item_selected", %{value: selected}, assigns) do
      index = selected |> String.replace_prefix("row-", "") |> String.to_integer() |> Kernel.-(1)

      {:noreply,
       %{
         assigns
         | selected: selected,
           selected_index: index,
           reveal: selected,
           reveal_index: index
       }}
    end

    defp item(index) do
      assigns = %{id: "row-#{index + 1}"}

      ~GPUI"""
      <UI.virtual_list_item id={assigns.id}>
        <div class="flex items-center h-[40px] px-3">
          <text class="text-white">{assigns.id}</text>
        </div>
      </UI.virtual_list_item>
      """
    end
  end

  defmodule ScrollClickApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(420, 420)

           root(ScrollClickView,
             total_count: 1000,
             range: %{first: 0, last: 32},
             selected: "row-1000",
             selected_index: 999,
             reveal: "row-1000",
             reveal_index: 999,
             top_clicks: 0
           )
         end
       ]}
    end
  end

  defmodule ChromeView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-[440px] h-[280px] bg-slate-900">
        <div
          id="chrome-drag"
          class="flex items-center w-full h-[48px] px-4 bg-slate-800"
          window_control="drag"
        >
          <text class="text-white">Chrome</text>
          <div class="flex grow" />
          <button id="chrome-close" class="w-[48px] h-[36px] text-white" window_control="close">
            Close
          </button>
        </div>
        <div class="flex grow p-5">
          <text class="text-white">Close requests: {assigns.close_requests}</text>
        </div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_window_event(:close_request, _event, assigns),
      do: {:noreply, %{assigns | close_requests: assigns.close_requests + 1}}

    def handle_window_event(_event, _payload, assigns), do: {:noreply, assigns}
  end

  defmodule ChromeApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(440, 280)
           chrome(:content)
           root(ChromeView, close_requests: 0)
         end
       ]}
    end
  end

  defmodule ClickPadView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="pad" class="flex w-full h-full items-center justify-center bg-slate-900 text-white" phx-click="clicked">
        <text>{assigns.label}: {assigns.clicks}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("clicked", _event, assigns),
      do: {:noreply, %{assigns | clicks: assigns.clicks + 1}}
  end

  defmodule ClickPadApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title, size: {width, height}, label: label}) do
      {:ok,
       [
         window title do
           size(width, height)
           root(ClickPadView, label: label, clicks: 0)
         end
       ]}
    end
  end

  test "recovers activation and delivers wheel and click input when another OS process covers the window",
       %{desktop: desktop, tmp_dir: tmp} do
    title = "GPUI MacOS Covered List #{System.unique_integer([:positive])}"

    runtime =
      start_runtime!(desktop, app: ScrollClickApp, args: %{title: title}, poll_interval: 10)

    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    assert %{first: first, last: 1000} = current_or_await_range(runtime, &(&1.last == 1000))
    assert first > 900

    target_info = Desktop.window_info!(desktop, window)
    cover_with_other_process!(desktop, title, target_info, [{120, 200}], tmp)

    assert {:ok, generation} = GPUI.Runtime.frame_token(runtime, 1)
    Desktop.scroll!(desktop, window, at: {120, 200}, delta: {0, 720})
    assert :ok = GPUI.Runtime.request_frame(runtime)
    Desktop.await_frame_after!(runtime, 1, generation)

    scrolled = await_range(runtime, &(&1.first < first and &1.last < 1000))
    assert scrolled.first < first
    assert scrolled.last < 1000

    Desktop.click!(desktop, window, at: {120, 200})
    assert is_binary(await_selected(runtime))
  end

  test "recovers activation and delivers content-chrome drag and close click when another OS process covers the window",
       %{desktop: desktop, tmp_dir: tmp} do
    title = "GPUI MacOS Covered Chrome #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: ChromeApp, args: %{title: title})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    before = Desktop.window_info!(desktop, window)
    close_x = before.content_frame.width - 24
    cover_with_other_process!(desktop, title, before, [{220, 24}, {280, 64}, {close_x, 24}], tmp)

    Desktop.drag!(desktop, window, from: {220, 24}, to: {280, 64})

    after_drag =
      await_window_move(
        desktop,
        window,
        before.frame,
        System.monotonic_time(:millisecond) + 3_000
      )

    assert abs(after_drag.frame.x - before.frame.x) >= 20 or
             abs(after_drag.frame.y - before.frame.y) >= 20

    Desktop.click!(desktop, window, at: {after_drag.content_frame.width - 24, 24})

    assert_receive {:gpui, ^runtime,
                    %Update{snapshot: %{windows: [%{root: %{assigns: %{close_requests: 1}}}]}}},
                   3_000
  end

  test "window_info and top-edge clicks stay accurate immediately after window creation", %{
    desktop: desktop
  } do
    # During macOS's ~200ms window-open spring animation, CGWindowBounds oscillates by
    # several pixels while AX frame/content bounds already report the logical geometry.
    title = "GPUI MacOS Open Bounds #{System.unique_integer([:positive])}"

    runtime =
      start_runtime!(desktop, app: ScrollClickApp, args: %{title: title}, poll_interval: 10)

    window = Desktop.window!(desktop, title)

    samples =
      for _ <- 1..5 do
        Desktop.window_info!(desktop, window)
      end

    for info <- samples do
      assert_in_delta info.content_frame.width, 420.0, 1.0
      assert_in_delta info.content_frame.height, 420.0, 1.0
      assert info.content_frame.y > info.frame.y
    end

    Desktop.await_frame!(desktop, runtime, 1, window)
    Desktop.click!(desktop, window, at: {120, 16})

    assert_receive {:gpui, ^runtime,
                    %Update{snapshot: %{windows: [%{root: %{assigns: %{top_clicks: 1}}}]}}},
                   3_000
  end

  test "raises a target window above a covering window in the same process before clicking", %{
    desktop: desktop
  } do
    bottom_title = "GPUI MacOS Bottom #{System.unique_integer([:positive])}"
    top_title = "GPUI MacOS Top #{System.unique_integer([:positive])}"

    bottom = start_runtime!(desktop, app: ScrollClickApp, args: %{title: bottom_title})
    bottom_window = Desktop.window!(desktop, bottom_title)
    Desktop.await_frame!(desktop, bottom, 1, bottom_window)
    bottom_info = Desktop.window_info!(desktop, bottom_window)

    top =
      start_runtime!(desktop,
        app: ClickPadApp,
        args: %{title: top_title, size: {540, 520}, label: "cover"}
      )

    top_window = Desktop.window!(desktop, top_title)
    Desktop.await_frame!(desktop, top, 1, top_window)

    {cover_x, cover_y} = cover_origin(bottom_info, 540, 520)
    Inspector.move_window(top, {cover_x, cover_y})
    Inspector.settle(top)

    top_info = Desktop.window_info!(desktop, top_window)
    assert_covers_points!(top_info.frame, bottom_info.content_frame, [{120, 16}])

    Desktop.click!(desktop, bottom_window, at: {120, 16})

    assert_receive {:gpui, ^bottom,
                    %Update{snapshot: %{windows: [%{root: %{assigns: %{top_clicks: 1}}}]}}},
                   3_000

    assert %{windows: [%{root: %{assigns: %{clicks: 0}}}]} = GPUI.Runtime.snapshot!(top)
  end

  test "find-window preserves front-to-back order and delivers input to a raised older duplicate-title window",
       %{desktop: desktop} do
    title = "GPUI MacOS Duplicate #{System.unique_integer([:positive])}"

    older =
      start_runtime!(desktop,
        app: ClickPadApp,
        args: %{title: title, size: {400, 280}, label: "older"}
      )

    older_window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, older, 1, older_window)
    older_info = Desktop.window_info!(desktop, older_window)

    newer =
      start_runtime!(desktop,
        app: ClickPadApp,
        args: %{title: title, size: {400, 280}, label: "newer"}
      )

    Inspector.move_window(newer, {round(older_info.frame.x), round(older_info.frame.y)})
    Inspector.settle(newer)

    newer_window = Desktop.window!(desktop, title)
    assert newer_window != older_window
    Desktop.await_frame!(desktop, newer, 1, newer_window)
    newer_info = Desktop.window_info!(desktop, newer_window)
    assert_covers_points!(newer_info.frame, older_info.content_frame, [{120, 100}])

    # Raise the older window back to the front: find-window must follow CGWindowList
    # front-to-back order and select the older window, not the numerically larger ID.
    Inspector.activate(older)
    await_inspector_focus!(older, System.monotonic_time(:millisecond) + 3_000)

    found = Desktop.window!(desktop, title)
    assert found == older_window

    Desktop.click!(desktop, found, at: {120, 100})

    assert_receive {:gpui, ^older,
                    %Update{snapshot: %{windows: [%{root: %{assigns: %{clicks: 1}}}]}}},
                   3_000

    assert %{windows: [%{root: %{assigns: %{clicks: 0}}}]} = GPUI.Runtime.snapshot!(newer)

    # Targeting the occluded duplicate-title window by ID must raise it above its
    # identical-frame sibling instead of re-raising the frontmost window.
    Desktop.click!(desktop, newer_window, at: {120, 100})

    assert_receive {:gpui, ^newer,
                    %Update{snapshot: %{windows: [%{root: %{assigns: %{clicks: 1}}}]}}},
                   3_000

    assert %{windows: [%{root: %{assigns: %{clicks: 1}}}]} = GPUI.Runtime.snapshot!(older)
  end

  # Starts a separate visible GPUI OS process with a larger window positioned over the
  # target's action coordinates, taking macOS foreground focus and covering the target.
  defp cover_with_other_process!(desktop, target_title, target_info, points, tmp) do
    cover_title = "GPUI MacOS Cover #{System.unique_integer([:positive])}"
    wire = HeadlessProcess.start!(cover_title, tmp, headless: false)
    request!(wire, "settle")
    request!(wire, "resize", %{"width" => 640, "height" => 520})
    {cover_x, cover_y} = cover_origin(target_info, 640, 520)
    request!(wire, "move_window", %{"x" => cover_x, "y" => cover_y})
    request!(wire, "settle")

    cover_window = Desktop.window!(desktop, cover_title)
    cover_info = Desktop.window_info!(desktop, cover_window)
    assert_covers_points!(cover_info.frame, target_info.content_frame, points)

    child_pid =
      wire
      |> request!("eval", %{"code" => "System.pid()"})
      |> Map.fetch!("result")
      |> String.trim("\"")

    await_inactive!(
      desktop,
      child_pid,
      cover_title,
      target_title,
      System.monotonic_time(:millisecond) + 3_000
    )
  end

  defp cover_origin(%{frame: target, display: %{frame: display}}, width, height) do
    ideal_x = target.x + target.width / 2 - width / 2
    ideal_y = target.y + target.height / 2 - height / 2
    max_x = max(display.x, display.x + display.width - width)
    max_y = max(display.y, display.y + display.height - height)
    {round(min(max(ideal_x, display.x), max_x)), round(min(max(ideal_y, display.y), max_y))}
  end

  defp assert_covers_points!(cover_frame, content_frame, points) do
    for {x, y} <- points do
      screen_x = content_frame.x + x
      screen_y = content_frame.y + y

      assert screen_x > cover_frame.x and screen_x < cover_frame.x + cover_frame.width and
               screen_y > cover_frame.y and screen_y < cover_frame.y + cover_frame.height,
             "cover frame #{inspect(cover_frame)} does not cover action point #{inspect({screen_x, screen_y})} (local #{inspect({x, y})} in #{inspect(content_frame)})"
    end
  end

  defp await_inspector_focus!(runtime, deadline) do
    case Inspector.windows(runtime) do
      [%{focused: true}] ->
        :ok

      windows ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("expected window to become focused after activate, got #{inspect(windows)}")
        end

        Process.sleep(20)
        await_inspector_focus!(runtime, deadline)
    end
  end

  defp await_inactive!(desktop, child_pid, cover_title, target_title, deadline) do
    child = Desktop.window_presence!(desktop, child_pid, cover_title)
    mine = Desktop.window_presence!(desktop, System.pid(), target_title)

    cond do
      child == %{window: :on_screen, app_active: true} and
          mine == %{window: :on_screen, app_active: false} ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "expected covering child process to be active over target window; child=#{inspect(child)} target=#{inspect(mine)}"
        )

      true ->
        Process.sleep(20)
        await_inactive!(desktop, child_pid, cover_title, target_title, deadline)
    end
  end

  defp current_or_await_range(runtime, predicate) do
    range =
      runtime
      |> GPUI.Runtime.snapshot!()
      |> then(&hd(&1.windows))
      |> get_in([:root, :assigns, :range])

    if predicate.(range), do: range, else: await_range(runtime, predicate)
  end

  defp await_range(runtime, predicate) do
    receive do
      {:gpui, ^runtime, %Update{events: events}} ->
        case Enum.find_value(events, fn
               %{type: :range, event: "list_range", value: range} ->
                 if predicate.(range), do: range

               _event ->
                 nil
             end) do
          nil -> await_range(runtime, predicate)
          range -> range
        end
    after
      5_000 -> flunk("list did not emit the expected range")
    end
  end

  defp await_selected(runtime) do
    receive do
      {:gpui, ^runtime, %Update{events: events}} ->
        case Enum.find_value(events, fn
               %{type: :change, event: "item_selected", value: value} -> value
               _event -> nil
             end) do
          nil -> await_selected(runtime)
          value -> value
        end
    after
      5_000 -> flunk("list did not emit item_selected")
    end
  end

  defp await_window_move(desktop, window, before, deadline) do
    info = Desktop.window_info!(desktop, window)

    if info.frame.x != before.x or info.frame.y != before.y or
         System.monotonic_time(:millisecond) >= deadline do
      info
    else
      receive do
      after
        20 -> await_window_move(desktop, window, before, deadline)
      end
    end
  end
end
