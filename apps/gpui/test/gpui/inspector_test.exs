defmodule GPUI.InspectorTest do
  # The fake display reports injected input to the test through one shared owner.
  use GPUI.Test, async: false

  alias GPUI.Inspector

  # A display that reports a fixed layout and records the input dispatched to it, as the
  # native display does; everything else is the in-memory test display.
  defmodule LayoutDisplay do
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
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display
    # Indices follow the native renderer's pre-order numbering of ListView's tree, whose
    # root is the window's viewport (0).
    @impl GPUI.Display
    def inspect_layout(_display, window_id) do
      elements = [
        element(nil, 1, "div", {0, 0, 400, 300}, 0, ["scroll"],
          scroll: :persistent_term.get({__MODULE__, :scroll}, nil)
        ),
        element(nil, 3, "text", {10, 0, 80, 20}, 1, [], text: "Pages"),
        element("row-0", 4, "div", {0, 20, 400, 60}, 2, ["drop_target"]),
        element("grip-0", 5, "div", {10, 30, 20, 40}, 3, ["drag_source"], label: "Drag page 1"),
        element("remove-1", 7, "div", {300, 90, 90, 30}, 4, ["click"]),
        element(nil, 8, "text", {310, 95, 70, 20}, 5, [], text: "Take apart"),
        # A file drop target the tree doesn't have, so without a phx-drop handler.
        element("files", 20, "ui_drop_target", {200, 200, 150, 60}, 6, ["file_drop"])
      ]

      elements =
        if :persistent_term.get({__MODULE__, :vanished}, false),
          do: Enum.reject(elements, &(&1.id == "files")),
          else: elements

      # Elements a test adds; what a wheel turn moved (`shift`) is drawn that much higher.
      shifted = :persistent_term.get({__MODULE__, :shifted}, 0)

      # `fixed` elements stay put, and once it scrolled one with `reindex` stands that much
      # later in the tree (the app inserted elements before it).
      elements =
        for element <- elements ++ :persistent_term.get({__MODULE__, :extra}, []) do
          cond do
            "scroll" in element.features ->
              element

            element[:fixed] && shifted != 0 ->
              %{element | index: element.index + element[:reindex]}

            element[:fixed] ->
              element

            true ->
              %{element | y: element.y - shifted}
          end
        end

      # Each look is a newly drawn frame, as on a window that keeps drawing.
      {:ok,
       %{
         window_id: window_id,
         frame: System.unique_integer([:positive, :monotonic]),
         newly_enabled: false,
         width: 400.0,
         height: 300.0,
         elements: elements
       }}
    end

    # The window on a 1440×900 primary display and a 1920×1080 one to its right; a test may
    # put other values in `{LayoutDisplay, :window}`.
    @impl GPUI.Display
    def inspect_window(_display, window_id) do
      displays = [
        %{
          id: 1,
          bounds: [0.0, 0.0, 1440.0, 900.0],
          visible: [0.0, 25.0, 1440.0, 875.0],
          primary: true
        },
        %{
          id: 7,
          bounds: [1440.0, 0.0, 1920.0, 1080.0],
          visible: [1440.0, 0.0, 1920.0, 1040.0],
          primary: false
        }
      ]

      {:ok,
       Map.merge(
         %{
           id: window_id,
           x: 100.0,
           y: 80.0,
           width: 400.0,
           height: 300.0,
           scale: 2.0,
           scale_simulated: false,
           dpi: 192,
           minimized: false,
           maximized: false,
           fullscreen: false,
           display: 1,
           displays: displays
         },
         :persistent_term.get({__MODULE__, :window}, %{})
       )}
    end

    @impl GPUI.Display
    # A test scripts what the window does with input of a kind: `fail` (as when the window
    # has closed), `vanish` (the "files" drop target is gone from the next layouts) or
    # `shift` (a wheel turn moves everything but the scrollable areas, by its delta). A
    # window placed somewhere is there at once.
    def inject_input(_display, _window_id, %{kind: "place", x: x, y: y} = input) do
      send(:persistent_term.get({__MODULE__, :owner}), {:injected, input})
      window = :persistent_term.get({__MODULE__, :window}, %{})
      :persistent_term.put({__MODULE__, :window}, Map.merge(window, %{x: x / 1, y: y / 1}))
    end

    def inject_input(_display, _window_id, input) do
      send(:persistent_term.get({__MODULE__, :owner}), {:injected, input})

      case :persistent_term.get({__MODULE__, :script}, %{}) do
        %{fail: kind} when kind == input.kind ->
          {:error, :window_not_found}

        %{vanish: kind} when kind == input.kind ->
          :persistent_term.put({__MODULE__, :vanished}, true)

        # Where a wheel turn takes the scrollable area.
        %{scroll: scroll} when input.kind == "scroll" ->
          :persistent_term.put({__MODULE__, :scroll}, scroll)

        %{shift: true} when input.kind == "scroll" ->
          shifted = :persistent_term.get({__MODULE__, :shifted}, 0)
          :persistent_term.put({__MODULE__, :shifted}, shifted - input.delta_y)

        _script ->
          :ok
      end
    end

    def element(id, index, tag, {x, y, w, h}, order, features, extra \\ []),
      do: %{
        id: id,
        index: index,
        tag: tag,
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: order,
        features: features,
        role: nil,
        label: extra[:label],
        text: extra[:text],
        scroll: extra[:scroll]
      }
  end

  defmodule ListView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <div class="p-2"><text>{assigns.title}</text></div>
        <div id="row-0" phx-item-drop="dropped">
          <div id="grip-0" drag_id="page-0" drag_label="Page 1" accessibility_role="group" accessibility_label="Drag page 1"><text>⠿</text></div>
        </div>
        <div id="remove-1" phx-click="removed"><text>Take apart</text></div>
      </div>
      """
    end
  end

  defmodule ListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "List" do
           root(ListView, title: "Pages")
         end
       ]}
    end
  end

  setup do
    :persistent_term.put({LayoutDisplay, :owner}, self())
    :persistent_term.put({LayoutDisplay, :script}, %{})
    :persistent_term.put({LayoutDisplay, :vanished}, false)
    :persistent_term.erase({LayoutDisplay, :scroll})
    :persistent_term.erase({LayoutDisplay, :extra})
    :persistent_term.erase({LayoutDisplay, :shifted})
    :persistent_term.erase({LayoutDisplay, :window})
    %{runtime: start_runtime!(ListApp, display: LayoutDisplay)}
  end

  test "under a point: topmost first, and per interaction the element that would take it",
       %{runtime: runtime} do
    hit = Inspector.at(runtime, {20, 40})

    assert hit.top == "grip-0"
    assert Enum.map(hit.stack, &(&1[:id] || &1.tag)) == ["grip-0", "row-0", "div"]

    assert hit.handlers == %{
             "drag_source" => "grip-0",
             "drop_target" => "row-0",
             "scroll" => "div #1"
           }

    # Right and bottom edges are open: a row's bottom edge belongs to what is below it.
    assert Inspector.at(runtime, {200, 80}).handlers["drop_target"] == nil
    assert Inspector.at(runtime, {500, 20}).stack == []
  end

  test "a click goes to the centre of its target, by id, label or a text run's text",
       %{runtime: runtime} do
    by_text = Inspector.click(runtime, "Take apart")
    assert by_text.point == [345.0, 105.0]
    assert by_text.hit.handlers["click"] == "remove-1"

    assert_received {:injected, %{kind: "move", x: 345.0, y: 105.0}}
    assert_received {:injected, %{kind: "down", button: "left"}}
    assert_received {:injected, %{kind: "up", button: "left"}}

    assert Inspector.click(runtime, "Drag page 1").point == [20.0, 50.0]
    assert Inspector.click(runtime, "remove-1").point == [345.0, 105.0]

    error = assert_raise ArgumentError, fn -> Inspector.click(runtime, "Take") end
    assert error.message =~ ~s(close: text "Take apart")
  end

  test "an action nothing answers says so instead of reporting success", %{runtime: runtime} do
    assert %{handled: 0, assigns_changed: [], verdict: "no effect: nothing handled"} =
             Inspector.click(runtime, "remove-1").effect
  end

  test "a drag presses at the source, moves with the button held and releases at the target",
       %{runtime: runtime} do
    result = Inspector.drag(runtime, "grip-0", {200, 100}, steps: 2)

    assert_received {:injected, %{kind: "down", x: 20.0, y: 50.0}}
    assert_received {:injected, %{kind: "move", x: 110.0, y: 75.0, button: "left"}}
    assert_received {:injected, %{kind: "move", x: 200.0, y: 100.0, button: "left"}}
    assert_received {:injected, %{kind: "up", x: 200.0, y: 100.0}}

    # Nothing natively answered, so no item_drag_start came back.
    assert result.outcome == "no drag started from grip-0 (no item_drag_start event)"

    assert Inspector.drag(runtime, {200, 200}, {200, 40}).outcome =~
             "nothing under the press is a drag source"
  end

  # Here the source sits in a pane of its own, but the window moves it anyway when the
  # list scrolls the target into view: the press can't land where the source was.
  test "a drag whose source scrolls away as its target comes into view says so",
       %{runtime: runtime} do
    :persistent_term.put({LayoutDisplay, :script}, %{shift: true})

    :persistent_term.put({LayoutDisplay, :extra}, [
      LayoutDisplay.element("pane", 30, "div", {300, 0, 100, 300}, 7, ["scroll"]),
      LayoutDisplay.element("grip-9", 31, "div", {310, 20, 20, 20}, 8, ["drag_source"]),
      LayoutDisplay.element("row-9", 32, "div", {10, 320, 280, 30}, 9, ["drop_target"])
    ])

    error = assert_raise ArgumentError, fn -> Inspector.drag(runtime, "grip-9", "row-9") end

    assert error.message ==
             ~s(no drag: div #grip-9 scrolled out of view in div #pane when "row-9" was ) <>
               "brought into view"

    refute_received {:injected, %{kind: "down"}}
  end

  # The app inserts elements before the source while the target scrolls into view: the
  # source's tree position changes, but it is the same element, where it was.
  test "a drag whose source only changed its tree position presses it", %{runtime: runtime} do
    :persistent_term.put({LayoutDisplay, :script}, %{shift: true})

    :persistent_term.put({LayoutDisplay, :extra}, [
      LayoutDisplay.element("pane", 30, "div", {300, 0, 100, 300}, 7, ["scroll"]),
      "grip-9"
      |> LayoutDisplay.element(31, "div", {310, 20, 20, 20}, 8, ["drag_source"])
      |> Map.merge(%{fixed: true, reindex: 100}),
      LayoutDisplay.element("row-9", 32, "div", {10, 320, 280, 30}, 9, ["drop_target"])
    ])

    result = Inspector.drag(runtime, "grip-9", "row-9")
    assert result.outcome == "no drag started from grip-9 (no item_drag_start event)"
    assert_received {:injected, %{kind: "down", x: 320.0, y: 30.0}}
  end

  # The source moves up with the scroll that brings the target into view, still in view:
  # the press lands where it is now, at the same place in it the drag asked for.
  test "a drag whose source moved presses it where it is now, at its position",
       %{runtime: runtime} do
    :persistent_term.put({LayoutDisplay, :script}, %{shift: true})

    :persistent_term.put({LayoutDisplay, :extra}, [
      LayoutDisplay.element("pane", 30, "div", {300, 0, 100, 300}, 7, ["scroll"]),
      LayoutDisplay.element("grip-9", 31, "div", {310, 200, 20, 20}, 8, ["drag_source"]),
      LayoutDisplay.element("row-9", 32, "div", {10, 320, 280, 30}, 9, ["drop_target"])
    ])

    Inspector.drag(runtime, %{test_id: "grip-9", position: [4, 4]}, "row-9")
    # Scrolled 58 up (the row's bottom past the view, and 8 more): from y 200 to 142.
    assert_received {:injected, %{kind: "down", x: 314.0, y: 146.0}}
  end

  test "a file drop enters at the nearest window edge with the paths, moves, then drops or leaves",
       %{runtime: runtime} do
    dir = Path.join(System.tmp_dir!(), "gpui-drop-files-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "a.txt"), "a")
    File.mkdir_p!(Path.join(dir, "folder"))
    # Relative paths are the working directory's (as the OS names it: /private/var on macOS).
    paths =
      File.cd!(dir, fn ->
        Inspector.drop_files(runtime, "files", ["a.txt", "folder"], steps: 2)
        [Path.join(File.cwd!(), "a.txt"), Path.join(File.cwd!(), "folder")]
      end)

    # Its centre (275, 230) is nearest the bottom edge of the 400×300 window.
    assert_received {:injected, %{kind: "file_enter", x: 275.0, y: 299.0, paths: ^paths}}
    assert_received {:injected, %{kind: "file_move", x: 275.0, y: 264.5}}
    assert_received {:injected, %{kind: "file_move", x: 275.0, y: 230.0}}
    assert_received {:injected, %{kind: "file_drop", x: 275.0, y: 230.0}}

    # Nothing natively answered with a drop event.
    result = Inspector.drop_files(runtime, "files", paths)
    assert result.outcome == "no drop: drop target files has no phx-drop handler"
    assert result.end_hit.handlers["file_drop"] == "files"
    assert result.paths == paths

    injected_kinds()
    cancelled = Inspector.drop_files(runtime, "files", paths, cancel: true, steps: 1)
    assert injected_kinds() == ~w(file_enter file_move file_exit)

    assert cancelled.outcome ==
             "cancelled: the files left the window without a drop (it was over drop target files)"

    assert Inspector.drop_files(runtime, "remove-1", paths).outcome ==
             ~s(no drop: released over text "Take apart", which is no drop target for files)
  end

  test "a file drop carries only files that exist", %{runtime: runtime} do
    missing =
      Path.join(System.tmp_dir!(), "gpui-no-such-file-#{System.unique_integer()}")
      |> Path.expand()

    assert_raise ArgumentError, ~r/no such file or directory: #{Regex.escape(missing)}/, fn ->
      Inspector.drop_files(runtime, "files", [missing])
    end

    assert_raise ArgumentError, ~r/at least one path/, fn ->
      Inspector.drop_files(runtime, "files", [])
    end

    refute_received {:injected, _input}
  end

  test "a file drag that fails on the way still leaves the window", %{runtime: runtime} do
    # The window closes under the drag: the next move can't reach it.
    :persistent_term.put({LayoutDisplay, :script}, %{fail: "file_move"})

    assert_raise ArgumentError, ~r/input file_move failed: :window_not_found/, fn ->
      Inspector.drop_files(runtime, "files", [System.tmp_dir!()], steps: 3)
    end

    assert injected_kinds() == ~w(file_enter file_move file_exit)
  end

  test "a file drop is diagnosed from the window as it is at the release", %{runtime: runtime} do
    # The drag-enter handler takes the drop target away.
    :persistent_term.put({LayoutDisplay, :script}, %{vanish: "file_enter"})
    result = Inspector.drop_files(runtime, "files", [System.tmp_dir!()], steps: 1)

    assert result.outcome == "no drop: released over div #1, which is no drop target for files"
    assert result.end_hit.handlers["file_drop"] == nil
  end

  # The kinds of input injected since the last look, in order.
  defp injected_kinds do
    receive do
      {:injected, %{kind: kind}} -> [kind | injected_kinds()]
    after
      0 -> []
    end
  end

  # The input method edits injected since the last look: kind, text and selection.
  defp injected_compositions do
    receive do
      {:injected, %{kind: "focus"}} ->
        injected_compositions()

      {:injected, %{kind: kind} = input} ->
        [{kind, input[:key], input[:delta_x], input[:delta_y]} | injected_compositions()]
    after
      0 -> []
    end
  end

  # The input injected since the last look, in order, with the keys that matter.
  defp injected(keys) do
    receive do
      {:injected, input} -> [Map.take(input, keys) | injected(keys)]
    after
      0 -> []
    end
  end

  test "compose focuses the input and makes an input method's edits in it",
       %{runtime: runtime} do
    compose = &Inspector.compose(runtime, "remove-1", &1, [force: true] ++ &2)

    # Marked, the caret at its end or a selection in it, in UTF-16 code units.
    assert %{composed: "にほん"} = compose.("にほん", [])
    compose.("😀かな", selection: {1, 3})
    compose.("日本", commit: true)
    compose.(nil, commit: true)
    compose.(nil, cancel: true)

    assert injected_compositions() == [
             {"compose_mark", "にほん", 3, 3},
             {"compose_mark", "😀かな", 2, 4},
             {"compose_commit", "日本", nil, nil},
             {"compose_keep", nil, nil, nil},
             {"compose_cancel", nil, nil, nil}
           ]

    # Dead keys: an accent is marked until the next key commits what they compose.
    compose.("´ea´ ¨q^", dead_keys: true)

    assert injected_compositions() == [
             {"compose_mark", "´", 1, 1},
             {"compose_commit", "é", nil, nil},
             {"text", "a", nil, nil},
             {"compose_mark", "´", 1, 1},
             {"compose_commit", "´", nil, nil},
             {"compose_mark", "¨", 1, 1},
             {"compose_commit", "¨q", nil, nil},
             {"compose_mark", "^", 1, 1}
           ]

    for {text, opts} <- [
          {nil, []},
          {"x", commit: true, cancel: true},
          {"x", cancel: true},
          {"x", selection: {2, 1}},
          {"x", selection: {0, 2}},
          {"x", commit: true, selection: {0, 1}}
        ] do
      assert_raise ArgumentError, ~r/^compose/, fn -> compose.(text, opts) end
    end

    refute_received {:injected, _input}
  end

  test "a swipe is a scroll gesture that starts, moves the content with the fingers and ends",
       %{runtime: runtime} do
    Inspector.swipe(runtime, {200, 150}, :up, distance: 90, steps: 3)

    assert [
             %{kind: "move"},
             %{kind: "scroll", key: "start"},
             %{kind: "scroll", key: "move", delta_y: -30.0, delta_x: +0.0},
             %{kind: "scroll", key: "move", delta_y: -30.0},
             %{kind: "scroll", key: "move", delta_y: -30.0},
             %{kind: "scroll", key: "end"}
           ] = injected([:kind, :key, :delta_x, :delta_y])

    Inspector.swipe(runtime, {200, 150}, :left, distance: 40, steps: 1)

    assert [_move, _start, %{delta_x: -40.0, delta_y: +0.0}, _end] =
             injected([:delta_x, :delta_y])

    assert_raise ArgumentError, ~r/swipe needs a direction/, fn ->
      Inspector.swipe(runtime, {200, 150}, :up, distance: 0)
    end
  end

  test "a touch taps where it lands, or drags the finger and lifts it where it stopped",
       %{runtime: runtime} do
    Inspector.touch(runtime, {200, 150})

    assert [
             %{kind: "touch", key: "start", x: 200.0, y: 150.0, clicks: 1},
             %{kind: "touch", key: "end", x: 200.0, y: 150.0, clicks: 1}
           ] = injected([:kind, :key, :x, :y, :clicks])

    Inspector.touch(runtime, {200, 150}, by: {0, -90}, steps: 3)

    assert [
             %{key: "start", y: 150.0},
             %{key: "move", y: 120.0},
             %{key: "move", y: 90.0},
             %{key: "move", y: 60.0},
             %{key: "end", y: 60.0}
           ] = injected([:key, :y])
  end

  test "a long press holds the press for its duration before the release",
       %{runtime: runtime} do
    started = System.monotonic_time(:millisecond)
    assert %{held_ms: 120} = Inspector.long_press(runtime, "remove-1", duration: 120)
    assert System.monotonic_time(:millisecond) - started >= 120
    assert [%{kind: "move"}, %{kind: "down"}, %{kind: "up"}] = injected([:kind])

    Inspector.long_press(runtime, "remove-1", duration: 0, touch: true)

    assert [%{kind: "touch", key: "start"}, %{kind: "touch", key: "end"}] =
             injected([:kind, :key])
  end

  test "a window moves to screen points, or into a display's corner or centre",
       %{runtime: runtime} do
    assert %{screen: %{x: 140.0, y: 90.0}} = Inspector.move_window(runtime, {140, 90})
    assert [%{kind: "place", x: 140, y: 90}] = injected([:kind, :x, :y])

    # From the other display's top-left corner.
    Inspector.move_window(runtime, {10, 20}, display: 7)
    assert [%{x: 1450.0, y: 20.0}] = injected([:x, :y])

    # Centred in its visible area: (1920 - 400) / 2 right of it, (1040 - 300) / 2 down.
    Inspector.move_window(runtime, nil, display: 7)
    assert [%{x: 2200.0, y: 370.0}] = injected([:x, :y])

    assert_raise ArgumentError, ~r/no display 3; displays: 1, 7/, fn ->
      Inspector.move_window(runtime, nil, display: 3)
    end

    assert [%{id: 1, primary: true}, %{id: 7}] = Inspector.displays(runtime)
  end

  test "a window state the window system never reports fails naming where the window is",
       %{runtime: runtime} do
    assert_raise ArgumentError,
                 ~r/maximize: .*didn't get the window there.*maximized: false/,
                 fn ->
                   Inspector.maximize(runtime, timeout: 200)
                 end

    assert [%{kind: "maximize"}] = injected([:kind])

    # Already there: it returns the state.
    :persistent_term.put({LayoutDisplay, :window}, %{minimized: true})
    assert %{minimized: true, display: 1, scale: 2.0, events: []} = Inspector.minimize(runtime)
  end

  test "a simulated display scale reads back as simulated", %{runtime: runtime} do
    :persistent_term.put({LayoutDisplay, :window}, %{scale: 1.5, dpi: 144, scale_simulated: true})
    assert %{scale: 1.5, dpi: 144, simulated: true} = Inspector.display_scale(runtime, 1.5)
    assert [%{kind: "display_scale", x: 1.5}] = injected([:kind, :x])

    assert_raise ArgumentError, ~r/display_scale must be a positive number/, fn ->
      Inspector.display_scale(runtime, 0)
    end
  end

  test "a scroll checks the offset the wheel left the scrollable area at", %{runtime: runtime} do
    script = fn after_scroll ->
      :persistent_term.put({LayoutDisplay, :script}, %{scroll: after_scroll})
    end

    :persistent_term.put({LayoutDisplay, :scroll}, [0.0, 0.0, 0.0, 200.0])

    script.([0.0, 40.0, 0.0, 200.0])

    assert %{scrolled: %{offset: [+0.0, 40.0], max: [+0.0, 200.0], moved: [+0.0, 40.0]}} =
             Inspector.scroll(runtime, {200, 150}, {0, 40})

    assert_received {:injected, %{kind: "scroll", delta_y: -40}}

    # It could scroll down further, but the wheel left it where it was.
    assert_raise ArgumentError,
                 ~r/left it at \[0\.0, 40\.0\]; it should have reached \[0\.0, 80\.0\]/,
                 fn ->
                   Inspector.scroll(runtime, {200, 150}, {0, 40})
                 end

    # It moved, but not by what the wheel turned.
    script.([0.0, 200.0, 0.0, 200.0])

    assert_raise ArgumentError, ~r/took it to \[0\.0, 200\.0\], not \[0\.0, 80\.0\]/, fn ->
      Inspector.scroll(runtime, {200, 150}, {0, 40})
    end

    # At the bottom there is nowhere further down to go.
    assert %{scrolled: %{offset: [+0.0, 200.0], moved: [+0.0, +0.0]}} =
             Inspector.scroll(runtime, {200, 150}, {0, 40})
  end

  # The kinds and keys of input injected since the last look, in order.
  defp injected_keys do
    receive do
      {:injected, %{kind: kind} = input} -> [{kind, input[:key]} | injected_keys()]
    after
      0 -> []
    end
  end

  # A keystroke observed where nothing has focus, an auto-repeat of it, its release.
  defp key_observed(key), do: %{kind: :key, key: key, text: nil, modifiers: [], focused: nil}
  defp held(observed), do: Map.put(observed, :held, true)
  defp key_up(observed), do: %{kind: :key_up, key: observed.key, modifiers: observed.modifiers}

  # `observed`, then a click on `target` at `point`.
  defp pressed(observed, target, point, element \\ %{type: :div, value: nil, precise: false}) do
    observed ++
      for kind <- [:down, :up] do
        %{
          kind: kind,
          point: point,
          button: "left",
          clicks: 1,
          modifiers: [],
          target: target,
          position: [5, 5],
          element: element
        }
      end
  end

  # Records `observed` as a flow and replays it, which passes.
  defp replay!(runtime, observed) do
    recording =
      Enum.reduce(observed, Inspector.Recording.new(), &Inspector.Recording.add(&2, &1))

    assert {:ok, flow} =
             Inspector.Flow.parse(Inspector.Recording.flow(recording, "replay"), "replay")

    assert %{passed: true} = Inspector.Flow.run(runtime, flow, health: false)
    flow
  end

  # How often a shortcut on `key` that runs once per press (`repeat: false`) runs: for
  # each of its key downs, not their auto-repeats (a "key" input is pressed and released).
  defp presses(injected, key),
    do: Enum.count(injected, &(&1 in [{"key_down", key}, {"key", key}]))

  defp live_presses(observed, key),
    do: Enum.count(observed, &(match?(%{kind: :key, key: ^key}, &1) and &1[:held] != true))

  test "typing sends one character at a time", %{runtime: runtime} do
    Inspector.type(runtime, "ab")
    assert_received {:injected, %{kind: "text", key: "a"}}
    assert_received {:injected, %{kind: "text", key: "b"}}
  end

  test "the tree carries bounds by id, and by tree position for nodes without one",
       %{runtime: runtime} do
    tree = Inspector.tree(runtime)

    assert [%{text: "Pages", bounds: %{x: 10.0}}, row, remove] = tree
    assert %{id: "row-0", events: %{"item-drop" => "dropped"}, bounds: %{y: 20.0}} = row

    assert [%{id: "grip-0", drag_id: "page-0", label: "Drag page 1", features: ["drag_source"]}] =
             row.children

    assert %{id: "remove-1", children: [%{text: "Take apart", bounds: %{x: 310.0}}]} = remove
  end

  test "find matches ids, labels and text, case-insensitive", %{runtime: runtime} do
    assert Enum.map(Inspector.find(runtime, "ROW"), & &1.id) == ["row-0"]

    # The text run, and the clickable element it names.
    assert [%{id: "remove-1", role: "button", name: "Take apart"}, %{text: "Take apart"}] =
             Inspector.find(runtime, "take a")
  end

  test "waiting for something that never appears times out with a reason", %{runtime: runtime} do
    assert Inspector.wait_for(runtime, "grip").found |> length() == 1

    assert_raise ArgumentError, ~r/timed out waiting for "nowhere" to appear/, fn ->
      Inspector.wait_for(runtime, "nowhere", timeout: 150)
    end
  end

  # A form whose display plays the native renderer's part: an injected click on the
  # checkbox toggles it and typing changes the controlled input, through the app.
  defmodule FormDisplay do
    @behaviour GPUI.Display

    alias GPUI.Inspector.NativeUI

    @languages ~w(rust elixir zig)

    @impl GPUI.Display
    defdelegate start_link(opts), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate sync(display, snapshot), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    @impl GPUI.Display
    def inject_event(display, event) do
      send(owner(), {:display_event, event})
      GPUI.Test.Display.inject_event(display, event)
    end

    @impl GPUI.Display
    def inspect_layout(_display, window_id) do
      elements =
        [
          element(nil, 1, "div", {0, 0, 400, 300}, 0, []),
          element("name", 2, "input", {10, 10, 200, 30}, 1, ["focus"], role: "textbox"),
          element("agree", 3, "div", {10, 50, 100, 30}, 2, ["click"], label: "Agree"),
          element(nil, 4, "text", {15, 55, 50, 20}, 3, [], text: "Agree"),
          element("save", 5, "div", {10, 90, 80, 30}, 4, ["click"]),
          element(nil, 6, "text", {15, 95, 40, 20}, 5, [], text: "Save")
        ] ++ status_elements() ++ :persistent_term.get({__MODULE__, :extra}, [])

      {:ok,
       %{
         window_id: window_id,
         frame: System.unique_integer([:positive, :monotonic]),
         newly_enabled: false,
         width: 400.0,
         height: 300.0,
         elements: elements
       }}
    end

    # The live status line, when the form shows one.
    defp status_elements do
      case Inspector.assigns(:persistent_term.get({__MODULE__, :runtime})).status do
        nil ->
          []

        status ->
          [
            element("status", 7, "div", {10, 130, 200, 20}, 6, []),
            element(nil, 8, "text", {15, 132, 150, 16}, 7, [], text: status)
          ]
      end
    end

    @impl GPUI.Display
    def inject_input(_display, _window_id, input) do
      send(owner(), {:injected, input})
      handle_input(input, :persistent_term.get({__MODULE__, :runtime}))
      :ok
    end

    # Releasing over the checkbox toggles it.
    defp handle_input(%{kind: "up", x: x, y: y}, runtime)
         when x >= 10 and x < 110 and y >= 50 and y < 80,
         do: GPUI.Test.click(runtime, "toggle")

    defp handle_input(%{kind: "key", key: "secondary-a"}, _runtime),
      do: :persistent_term.put({__MODULE__, :selected}, true)

    defp handle_input(%{kind: "key", key: "backspace"}, runtime),
      do: GPUI.Test.change(runtime, "named", "")

    # Typing replaces the selection, else appends to the input's value.
    defp handle_input(%{kind: "text", key: character}, runtime) do
      selected = :persistent_term.get({__MODULE__, :selected}, false)
      :persistent_term.put({__MODULE__, :selected}, false)
      name = if selected, do: "", else: Inspector.assigns(runtime).name
      GPUI.Test.change(runtime, "named", name <> character)
    end

    # The language select, when the form has one: a click opens its list on the current
    # option, arrows move through it and enter chooses, as the native select does.
    defp handle_input(%{kind: "up", x: x, y: y}, runtime)
         when x >= 10 and x < 170 and y >= 160 and y < 190 do
      current = Inspector.assigns(runtime).language

      :persistent_term.put(
        {__MODULE__, :highlight},
        Enum.find_index(@languages, &(&1 == current))
      )
    end

    defp handle_input(%{kind: "key", key: key}, runtime) when key in ~w(up down enter) do
      case {:persistent_term.get({__MODULE__, :highlight}, nil), key} do
        {nil, _key} ->
          :ok

        {at, "down"} ->
          :persistent_term.put({__MODULE__, :highlight}, min(at + 1, length(@languages) - 1))

        {at, "up"} ->
          :persistent_term.put({__MODULE__, :highlight}, max(at - 1, 0))

        {at, "enter"} ->
          :persistent_term.erase({__MODULE__, :highlight})
          GPUI.Test.change(runtime, "language_changed", Enum.at(@languages, at))
      end
    end

    defp handle_input(_input, _runtime), do: :ok

    # Menus and file dialogs as GPUI.Display.Native keeps them while inspecting.
    @impl GPUI.Display
    def native_ui(_display, :describe),
      do: {:ok, NativeUI.describe(native_state())}

    def native_ui(_display, {:queue_answer, answer}) do
      state = NativeUI.queue(native_state(), answer)
      :persistent_term.put({__MODULE__, :native_ui}, state)
      {:ok, NativeUI.describe(state)}
    end

    def native_ui(_display, :take_opened) do
      {opened, state} = NativeUI.take_opened(native_state())
      :persistent_term.put({__MODULE__, :native_ui}, state)
      {:ok, opened}
    end

    def native_ui(_display, :clear_answers) do
      state = NativeUI.clear(native_state())
      :persistent_term.put({__MODULE__, :native_ui}, state)
      {:ok, NativeUI.describe(state)}
    end

    defp native_state, do: :persistent_term.get({__MODULE__, :native_ui})
    defp owner, do: :persistent_term.get({LayoutDisplay, :owner})

    defp element(id, index, tag, {x, y, w, h}, order, features, extra \\ []),
      do: %{
        id: id,
        index: index,
        tag: tag,
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: order,
        features: features,
        role: extra[:role],
        label: extra[:label],
        text: extra[:text]
      }

    def covering(id, bounds, order),
      do: element(id, 99, "div", bounds, order, ["click"])

    # The language select laid out after the form's controls (no status line shown).
    def language_select, do: element("language", 7, "ui_select", {10, 160, 160, 30}, 6, ["click"])

    # The Inbox folder (a tree item) laid out after the form's controls (no status line,
    # no select).
    def inbox_tab,
      do: [
        element("inbox", 7, "div", {10, 200, 100, 30}, 6, ["click"]),
        element(nil, 8, "text", {15, 205, 50, 20}, 7, [], text: "Inbox")
      ]
  end

  defmodule FormView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      status =
        if assigns.status do
          ~GPUI"""
          <div id="status" accessibility_role="status" accessibility_live="polite"><text>{assigns.status}</text></div>
          """
        else
          []
        end

      ~GPUI"""
      <div class="flex flex-col">
        <text_input id="name" value={assigns.name} placeholder="Name" phx-change="named" />
        <div id="agree" accessibility_role="checkbox" accessibility_label="Agree" accessibility_checked={assigns.agree} phx-click="toggle"><text>Agree</text></div>
        <div id="save" accessibility_role="button" accessibility_disabled={assigns.saving} phx-click="save"><text>Save</text></div>
        {status}
        <.language_select :if={assigns[:language]} value={assigns[:language]} />
        <div :if={assigns[:tab] != nil} id="inbox" accessibility_role="tree_item" accessibility_selected={assigns[:tab]} accessibility_expanded={assigns[:tab]} phx-click="pick"><text>Inbox</text></div>
      </div>
      """
    end

    # The element GPUI.UI.select builds (gpui_components isn't loaded in this app's tests).
    def language_select(assigns) do
      options =
        for {label, value} <- [{"Rust", "rust"}, {"Elixir", "elixir"}, {"Zig", "zig"}],
            do: %{label: label, value: value}

      %GPUI.Element{
        type: :ui_select,
        attrs: [
          id: "language",
          label: "Language",
          value: assigns.value,
          options: options,
          "phx-change": "language_changed"
        ]
      }
    end

    @impl GPUI.View
    def handle_event("named", %{value: value}, assigns) do
      # A controlled input whose app may rewrite what was typed.
      value = if assigns.shout, do: String.upcase(value), else: value
      {:noreply, %{assigns | name: value}}
    end

    def handle_event("toggle", _event, assigns),
      do: {:noreply, %{assigns | agree: not assigns.agree}}

    def handle_event("save", _event, assigns), do: {:noreply, %{assigns | status: "Saved"}}

    def handle_event("language_changed", %{value: language}, assigns),
      do: {:noreply, Map.put(assigns, :language, language)}

    def handle_event("pick", _event, assigns), do: {:noreply, %{assigns | tab: true}}

    def handle_event("open_file", %{value: paths}, assigns),
      do: {:noreply, %{assigns | file: paths}}
  end

  defmodule FormApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      assigns =
        Keyword.merge(
          [name: "", agree: false, saving: false, shout: false, file: nil, status: nil],
          args
        )

      {:ok,
       [
         window "Form" do
           root(FormView, assigns)
         end
       ]}
    end
  end

  describe "a form" do
    setup %{runtime: _list} = context do
      :persistent_term.put({FormDisplay, :native_ui}, GPUI.Inspector.NativeUI.new())
      :persistent_term.erase({FormDisplay, :extra})
      :persistent_term.erase({FormDisplay, :selected})
      :persistent_term.erase({FormDisplay, :highlight})
      args = Map.get(context, :form, [])
      runtime = start_runtime!(FormApp, display: FormDisplay, args: args)
      :persistent_term.put({FormDisplay, :runtime}, runtime)
      %{form: runtime}
    end

    test "an action leaves the caller's own runtime subscription and updates alone",
         %{form: form} do
      :ok = GPUI.Runtime.subscribe(form)
      source = GenServer.whereis(form)

      assert %{events: [_ | _]} = Inspector.check(form, role: "checkbox", name: "Agree")
      # The update the check made reached this process too, and wasn't taken by the action.
      assert_receive {:gpui, ^source, %GPUI.Runtime.Update{events: [_ | _]}}

      # Still subscribed afterwards: what the uncheck makes arrives too.
      drain = fn drain ->
        receive do
          {:gpui, ^source, _update} -> drain.(drain)
        after
          100 -> :ok
        end
      end

      drain.(drain)
      Inspector.uncheck(form, role: "checkbox", name: "Agree")
      assert_receive {:gpui, ^source, %GPUI.Runtime.Update{events: [_ | _]}}
    end

    test "elements carry their state, derived from the rendered tree", %{form: form} do
      layout = Inspector.layout(form)
      by_id = Map.new(layout.elements, &{&1[:id], &1})

      assert %{role: "textbox", value: "", editable: true, focused: false, visible: true} =
               by_id["name"]

      assert %{role: "checkbox", name: "Agree", checked: false, enabled: true} = by_id["agree"]
      assert %{role: "button", name: "Save", enabled: true} = by_id["save"]
    end

    test "selectors: role and name, exact or regex text, within, nth, and close candidates",
         %{form: form} do
      assert [%{id: "save"}] = Inspector.find(form, role: "button", name: "save")
      assert [] = Inspector.find(form, role: "button", name: "save", exact: true)
      assert [%{id: "save"}] = Inspector.find(form, role: "button", name: "Save", exact: true)
      assert [%{text: "Agree"}] = Inspector.find(form, text: "/^agr/i")
      assert [%{text: "Save"}] = Inspector.find(form, text: "Save", within: "save")
      assert [%{id: "agree"}] = Inspector.find(form, has_text: "Agree", test_id: "agree")

      assert %{target: ~s(text "Agree")} = Inspector.hover(form, %{"tag" => "text", "nth" => 0})
      assert %{target: ~s(text "Save")} = Inspector.hover(form, tag: "text", nth: -1)

      error =
        assert_raise ArgumentError, fn ->
          Inspector.click(form, [tag: "text"], timeout: 50)
        end

      assert error.message =~ "matches 2 elements"

      error =
        assert_raise ArgumentError, fn ->
          Inspector.click(form, [role: "button", name: "Sav it"], timeout: 50)
        end

      assert error.message =~ ~r/close: .*button "Save" #save/

      assert_raise ArgumentError, ~r/unknown selector key "colour"/, fn ->
        Inspector.find(form, %{"colour" => "red"})
      end
    end

    test "find puts the exact id first; #id is the id, as aria_snapshot writes it",
         %{form: form} do
      # Drawn before the Save button, whose id it contains.
      :persistent_term.put({FormDisplay, :extra}, [
        FormDisplay.covering("save-draft", {200, 90, 80, 30}, 0)
      ])

      found = &Enum.map(Inspector.find(form, &1), fn element -> element[:id] || element.text end)
      assert found.("save") == ["save", "Save", "save-draft"]
      assert found.("#save") == ["save", "save-draft"]

      assert %{target: ~s(button "Save" #save)} = Inspector.hover(form, "#save")

      # Shell quotes kept around #id (cmd.exe keeps '): still that id.
      assert %{target: ~s(button "Save" #save)} = Inspector.hover(form, "'#save'")
      assert %{target: ~s(button "Save" #save)} = Inspector.hover(form, ~s("#save"))

      # Other text in kept quotes: the error says what it names without them.
      error = assert_raise ArgumentError, fn -> Inspector.hover(form, "'save'", timeout: 50) end

      assert error.message =~
               ~s(the quotes are part of it: without them, "save" is button "Save" #save)
    end

    @tag form: [language: "rust"]
    test "a select's node in the tree lists its options, which the closed list doesn't show",
         %{form: form} do
      :persistent_term.put({FormDisplay, :extra}, [FormDisplay.language_select()])
      %{nodes: nodes} = Inspector.aria_snapshot(form, format: :tree)

      flatten = fn nodes, again ->
        Enum.flat_map(nodes, &[&1 | again.(&1[:children] || [], again)])
      end

      assert %{role: "combobox", value: "rust", options: options} =
               nodes |> flatten.(flatten) |> Enum.find(&(&1[:id] == "language"))

      assert Enum.map(options, &Map.take(&1, [:label, :value])) == [
               %{label: "Rust", value: "rust"},
               %{label: "Elixir", value: "elixir"},
               %{label: "Zig", value: "zig"}
             ]
    end

    @tag form: [saving: true]
    test "an action waits for its target to be enabled and says which check failed",
         %{form: form} do
      error = assert_raise ArgumentError, fn -> Inspector.click(form, "save", timeout: 100) end
      assert error.message =~ ~r/timed out after 100ms waiting for "save" to be enabled/
      refute_received {:injected, %{kind: "down"}}

      assert %{point: [50.0, 105.0]} = Inspector.click(form, "save", force: true)
    end

    test "an element drawn over the target that takes input is named as covering it",
         %{form: form} do
      :persistent_term.put({FormDisplay, :extra}, [
        FormDisplay.covering("toast", {0, 80, 400, 60}, 9)
      ])

      error = assert_raise ArgumentError, fn -> Inspector.click(form, "save", timeout: 100) end

      assert error.message =~
               ~s(to be the one receiving input there: button #toast would take input at [50, 105])
    end

    test "fill replaces a controlled input's text and waits until it shows it", %{form: form} do
      assert %{value: "Ada"} = Inspector.fill(form, [role: "textbox", name: "Name"], "Ada")
      assert Inspector.assigns(form).name == "Ada"
      assert_received {:injected, %{kind: "focus", key: "name"}}

      assert %{value: "Bo", effect: %{assigns_changed: [:name]}} =
               Inspector.fill(form, "name", "Bo")

      assert %{value: ""} = Inspector.clear(form, "name")
    end

    @tag form: [shout: true]
    test "fill fails with the value shown when the app rewrites the input", %{form: form} do
      error =
        assert_raise ArgumentError, fn -> Inspector.fill(form, "name", "ada", timeout: 200) end

      assert error.message =~ ~s(it shows "ADA", not "ada")
    end

    test "check clicks only when needed and verifies the state", %{form: form} do
      assert %{checked: true, effect: %{assigns_changed: [:agree]}} =
               Inspector.check(form, role: "checkbox", name: "Agree")

      assert %{checked: true, effect: %{verdict: "no action: already checked"}} =
               Inspector.check(form, "agree")

      assert %{checked: false} = Inspector.uncheck(form, "agree")

      assert_raise ArgumentError, ~r/has no checked state/, fn ->
        Inspector.check(form, "save")
      end
    end

    test "expect retries until the state holds, and fails with what it last saw", %{form: form} do
      assert %{pass: true, observed: "Agree"} = Inspector.expect(form, "agree", text: "agr")
      assert %{pass: true} = Inspector.expect(form, "agree", %{"checked" => false})
      assert %{pass: true, observed: 2} = Inspector.expect(form, [tag: "text"], count: 2)
      assert %{pass: true} = Inspector.expect(form, "nowhere", hidden: true)
      assert %{pass: true} = Inspector.expect(form, nil, assigns: ["agree"], equals: false)

      error =
        assert_raise ArgumentError, fn ->
          Inspector.expect(form, "agree", [checked: true], timeout: 100)
        end

      assert error.message =~ ~s(expect "agree" checked true failed after 100ms; observed false)

      assert_raise ArgumentError, ~r/observed "Agree"/, fn ->
        Inspector.expect(form, "agree", [text: "agree", exact: true], timeout: 50)
      end

      # Two text runs match: that is no "absent", hidden or not.
      assert_raise ArgumentError, ~r/observed .*matches 2 elements/, fn ->
        Inspector.expect(form, [tag: "text"], [hidden: true], timeout: 50)
      end
    end

    # What `mix gpui.inspect ARGV` prints against `runtime`'s own endpoint.
    defp cli(runtime, argv) do
      {:ok, server} = GenServer.start(GPUI.Inspector.Server, runtime: runtime, app: FormApp)
      file = :sys.get_state(server).file
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      try do
        Mix.Tasks.Gpui.Inspect.run(["--file", file | argv])
        assert_received {:mix_shell, :info, [output]}
        output
      after
        Mix.shell(shell)
        GenServer.stop(server)
      end
    end

    @tag form: [tab: false]
    test "expect selected and expanded, from the API, the endpoint and the CLI; unsaid is false",
         %{form: form} do
      :persistent_term.put({FormDisplay, :extra}, FormDisplay.inbox_tab())

      assert %{pass: true, observed: false} = Inspector.expect(form, "inbox", selected: false)
      # An element that doesn't say whether it is selected isn't.
      assert %{pass: true, observed: nil} = Inspector.expect(form, "save", selected: false)

      assert %{pass: true} =
               GPUI.Inspector.Server.run(form, "expect", %{
                 "target" => %{"role" => "tree_item", "name" => "Inbox"},
                 "expanded" => false
               })

      error =
        assert_raise ArgumentError, fn ->
          Inspector.expect(form, "inbox", [selected: true], timeout: 50)
        end

      assert error.message =~ ~s(expect "inbox" selected true failed after 50ms; observed false)

      GPUI.Test.click(form, "pick")
      assert %{pass: true, observed: true} = Inspector.expect(form, "inbox", selected: true)

      assert [%{id: "inbox", selected: true, expanded: true}] =
               Inspector.find(form, role: "tree_item")

      assert %{"pass" => true, "assertion" => %{"selected" => true}} =
               form
               |> cli(~w(expect {"role":"tree_item","name":"Inbox"} selected))
               |> JSON.decode!()

      assert %{"pass" => true, "assertion" => %{"expanded" => true}} =
               form |> cli(~w(expect #inbox expanded true)) |> JSON.decode!()

      # A flow, as a trace's flow.json writes the expect.
      {:ok, flow} =
        GPUI.Inspector.Flow.parse(
          JSON.decode!(~s([{"cmd": "expect", "args": {"target": "#inbox", "selected": true}}])),
          "selected"
        )

      assert %{passed: true, executed: 1} = GPUI.Inspector.Flow.run(form, flow, health: false)
    end

    test "find with nth gives that match only, as actions take it", %{form: form} do
      texts = &Enum.map(Inspector.find(form, &1), fn element -> element.text end)

      assert texts.(tag: "text") == ["Agree", "Save"]
      assert texts.(tag: "text", nth: 1) == ["Save"]
      assert texts.(%{"tag" => "text", "nth" => -1}) == ["Save"]
      assert texts.(tag: "text", nth: 2) == []

      assert %{found: [%{text: "Agree"}]} = Inspector.wait_for(form, tag: "text", nth: 0)
    end

    test "text matched as part of longer text says so, and how to match it whole",
         %{form: form} do
      assert %{found: [_, _], note: note} = Inspector.wait_for(form, "gree")
      assert note =~ ~s|"gree" matched 2 element(s) as a case-insensitive part|
      assert note =~ ~s({"text": "gree", "exact": true})
      refute Map.has_key?(Inspector.wait_for(form, "Agree"), :note)

      assert %{pass: true, note: note} = Inspector.expect(form, "agree", text: "agr")
      assert note =~ ~s("agr" passed as a case-insensitive part of "Agree")
      refute Map.has_key?(Inspector.expect(form, "agree", text: "Agree"), :note)
      refute Map.has_key?(Inspector.expect(form, "agree", text: "/^agr/i"), :note)
      refute Map.has_key?(Inspector.expect(form, "agree", text: "Agree", exact: true), :note)
    end

    @tag form: [saved_at: ~U[2026-12-19 10:30:00Z], due: ~D[2027-01-04]]
    test "dates and times travel as ISO 8601, and expect assigns compares them so",
         %{form: form} do
      assert %{saved_at: "2026-12-19T10:30:00Z", due: "2027-01-04"} =
               form
               |> GPUI.Inspector.Server.run("assigns", %{})
               |> GPUI.Inspector.Server.jsonable()

      assert %{pass: true} =
               GPUI.Inspector.Server.run(form, "expect", %{
                 "assigns" => ["saved_at"],
                 "equals" => "2026-12-19T10:30:00Z"
               })

      assert %{"saved_at" => "2026-12-19T10:30:00Z"} = form |> cli(["assigns"]) |> JSON.decode!()
    end

    @tag form: [zoom: 2000.0]
    test "the CLI writes floats out and prints the outline as text", %{form: form} do
      assert GPUI.Inspector.Server.encode!([2000.0, 0.0, -1.5e-7, 123.25, 1.0e21, 3]) ==
               "[2000.0,0.0,-0.00000015,123.25,1.0e21,3]"

      assert cli(form, ["assigns"]) =~ ~s("zoom": 2000.0)

      assert cli(form, ["aria_snapshot"]) ==
               """
               - textbox "Name" #name
               - checkbox "Agree" #agree
               - button "Save" #save\
               """

      assert %{"snapshot" => "- textbox" <> _} =
               form |> cli(~w(aria_snapshot --json)) |> JSON.decode!()
    end

    @tag form: [
           tags: MapSet.new(),
           pairs: MapSet.new([{"a", 1}, {:b, 2}]),
           point: {1, 2},
           nested: %{{:k, 1} => [{"x", :y}], sets: [MapSet.new([{1, 2}])]}
         ]
    test "expect assigns over the wire: a MapSet is a set of its elements, a tuple a list",
         %{form: form} do
      run = &GPUI.Inspector.Server.run(form, "expect", &1)

      assert %{pass: true} = run.(%{"assigns" => ["tags"], "equals" => []})
      assert %{pass: true} = run.(%{"assigns" => ["pairs"], "equals" => [["b", 2], ["a", 1]]})
      assert %{pass: true} = run.(%{"assigns" => ["pairs"], "equals" => [["a", 1], ["b", 2]]})
      assert %{pass: true} = run.(%{"assigns" => ["point"], "equals" => [1, 2]})

      assert %{pass: true} =
               run.(%{
                 "assigns" => ["nested"],
                 "equals" => %{"{:k, 1}" => [["x", "y"]], "sets" => [[[1, 2]]]}
               })

      # The struct a MapSet is made of is no set.
      error =
        assert_raise ArgumentError, fn ->
          run.(%{"assigns" => ["tags"], "equals" => %{"map" => %{}}, "timeout" => 50})
        end

      assert error.message =~ "observed MapSet.new([])"

      error =
        assert_raise ArgumentError, fn ->
          run.(%{"assigns" => ["pairs"], "equals" => [["a", 1]], "timeout" => 50})
        end

      assert error.message =~ ~s|expect assigns assigns [["a", 1]] failed|
      assert error.message =~ ~s|observed MapSet.new([{:b, 2}, {"a", 1}])|

      # What the endpoint replies, for expect and assigns, is JSON: sets and tuples as lists.
      reply =
        run.(%{"assigns" => ["pairs"], "equals" => [["b", 2], ["a", 1]]})
        |> GPUI.Inspector.Server.jsonable()
        |> JSON.encode!()
        |> JSON.decode!()

      assert Enum.sort(reply["observed"]) == [["a", 1], ["b", 2]]

      assigns =
        GPUI.Inspector.Server.run(form, "assigns", %{})
        |> GPUI.Inspector.Server.jsonable()
        |> JSON.encode!()
        |> JSON.decode!()

      assert %{"tags" => [], "point" => [1, 2], "nested" => nested} = assigns
      assert nested == %{"{:k, 1}" => [["x", "y"]], "sets" => [[[1, 2]]]}

      # A flow, as its JSON file gives it.
      {:ok, flow} =
        GPUI.Inspector.Flow.parse(
          JSON.decode!(~s([
            {"cmd": "expect", "args": {"assigns": ["tags"], "equals": []}},
            {"cmd": "expect", "args": {"assigns": ["pairs"], "equals": [["b", 2], ["a", 1]]}}
          ])),
          "sets"
        )

      assert %{passed: true, executed: 2} = GPUI.Inspector.Flow.run(form, flow, health: false)
    end

    test "#id is the element with that id, for every command taking a target",
         %{form: form} do
      run = &GPUI.Inspector.Server.run(form, &1, &2)

      assert %{target: ~s(checkbox "Agree" #agree), effect: %{assigns_changed: [:agree]}} =
               run.("click", %{"target" => "#agree"})

      assert %{pass: true} = run.("expect", %{"target" => "#agree", "checked" => true})
      assert %{pass: true} = run.("expect", %{"target" => "#agree", "text" => "Agree"})
      assert %{pass: true, observed: 1} = run.("expect", %{"target" => "#save", "count" => 1})
      assert %{value: "Ada"} = run.("fill", %{"target" => "#name", "text" => "Ada"})
      assert %{found: [%{id: "save"}]} = run.("wait_for", %{"query" => "#save"})

      within =
        GPUI.Inspector.Server.run(form, "aria_snapshot", %{"within" => "#agree"}).snapshot

      assert within == "- checkbox \"Agree\" #agree [checked]\n"

      # The id after the # whole: no other element whose id starts with it.
      error =
        assert_raise ArgumentError, fn ->
          run.("click", %{"target" => "#sav", "timeout" => 50})
        end

      assert error.message =~ ~s(nothing matches "#sav")
      assert error.message =~ ~r/close: .*button "Save" #save/

      # The target as a shell that keeps its quotes (cmd.exe) or a flow string carries it.
      assert %{target: ~s(checkbox "Agree" #agree)} = run.("click", %{"target" => "'#agree'"})
      assert %{pass: true} = run.("expect", %{"target" => "'#agree'", "checked" => false})
      assert %{pass: true} = run.("expect", %{"target" => ~s("#save"), "visible" => true})
    end

    test "the aria snapshot outlines roles, names and state", %{form: form} do
      assert Inspector.aria_snapshot(form).snapshot ==
               """
               - textbox "Name" #name
               - checkbox "Agree" #agree
               - button "Save" #save
               """

      Inspector.check(form, "agree")

      assert Inspector.aria_snapshot(form, within: "agree").snapshot ==
               "- checkbox \"Agree\" #agree [checked]\n"
    end

    @tag form: [status: "Ready"]
    test "a live region is named by its text, and its name follows the text", %{form: form} do
      assert Inspector.aria_snapshot(form, within: "status").snapshot ==
               "- status \"Ready\" #status [live=polite]\n"

      # The app changes the status line's text (the fake display answers only the checkbox).
      GPUI.Test.click(form, "save")

      assert Inspector.aria_snapshot(form, within: "status").snapshot ==
               "- status \"Saved\" #status [live=polite]\n"
    end

    test "queued file answers go to the next prompts in order; none queued means the system dialog",
         %{form: form} do
      # Answers are absolute paths (`c:/tmp/a.txt` on Windows).
      a = Path.expand("/tmp/a.txt")
      assert %{queued: [[^a]]} = Inspector.file_chooser(form, ["/tmp/a.txt"])
      assert %{queued: [[^a], nil]} = Inspector.file_chooser(form, :cancel)
      assert %{queued: [[^a], nil]} = Inspector.file_chooser(form)

      state = :persistent_term.get({FormDisplay, :native_ui})
      assert {:answer, [^a], state} = GPUI.Inspector.NativeUI.prompt(state)
      assert {:answer, nil, state} = GPUI.Inspector.NativeUI.prompt(state)
      assert :system_dialog = GPUI.Inspector.NativeUI.prompt(state)
    end

    test "clearing drops answers no dialog used, so the next dialog is the system's",
         %{form: form} do
      Inspector.file_chooser(form, ["/tmp/a.txt"])
      Inspector.file_chooser(form, :cancel)

      assert %{queued: []} = Inspector.file_chooser(form, :clear)
      state = :persistent_term.get({FormDisplay, :native_ui})
      assert :system_dialog = GPUI.Inspector.NativeUI.prompt(state)
    end

    test "opened lists what the app handed to the system, oldest first; clear forgets them",
         %{form: form} do
      state =
        GPUI.Inspector.NativeUI.new()
        |> GPUI.Inspector.NativeUI.queue(["/tmp/a.txt"])
        |> GPUI.Inspector.NativeUI.record_opened(:url, "https://example.com/help")
        |> GPUI.Inspector.NativeUI.record_opened(:path, "/tmp/report.pdf")

      :persistent_term.put({FormDisplay, :native_ui}, state)

      opened = [
        %{kind: :url, target: "https://example.com/help"},
        %{kind: :path, target: "/tmp/report.pdf"}
      ]

      assert Inspector.opened(form) == %{opened: opened}
      # Listing them leaves them, and file dialog answers stay apart.
      assert Inspector.file_chooser(form) == %{queued: [["/tmp/a.txt"]]}

      assert GPUI.Inspector.Server.run(form, "opened", %{"clear" => true}) == %{opened: opened}
      assert Inspector.opened(form) == %{opened: []}

      state = :persistent_term.get({FormDisplay, :native_ui})

      :persistent_term.put(
        {FormDisplay, :native_ui},
        GPUI.Inspector.NativeUI.record_opened(state, :reveal, "/tmp/out")
      )

      assert %{opened: [%{kind: :reveal, target: "/tmp/out"}]} = Inspector.opened(form)
      assert %{queued: [["/tmp/a.txt"]]} = Inspector.file_chooser(form)
    end

    test "a system dialog's answer is noted for a recording; other change events aren't" do
      alias GPUI.Inspector.NativeUI

      state =
        NativeUI.new()
        |> NativeUI.system_prompt(%{window_id: 1, event: "import"})
        |> NativeUI.system_prompt(%{window_id: 1, event: "export"})
        |> NativeUI.note_events([
          %{type: :change, window_id: 1, event: "title_changed", value: "Draft"},
          %{type: :change, window_id: 2, event: "import", value: ["/tmp/other.csv"]},
          %{type: :change, window_id: 1, event: "export", value: nil},
          %{type: :change, window_id: 1, event: "import", value: ["/tmp/a.csv", "/tmp/b.csv"]}
        ])

      assert {answered, state} = NativeUI.take_answered(state)

      assert answered == [
               %{window_id: 1, event: "export", value: nil},
               %{window_id: 1, event: "import", value: ["/tmp/a.csv", "/tmp/b.csv"]}
             ]

      # Answered dialogs are done: a later change with the same event is the app's own.
      state =
        NativeUI.note_events(state, [%{type: :change, window_id: 1, event: "import", value: []}])

      assert {[], _state} = NativeUI.take_answered(state)
    end

    test "opened keeps only the last 100, oldest first", %{form: form} do
      state =
        Enum.reduce(1..105, GPUI.Inspector.NativeUI.new(), fn n, state ->
          GPUI.Inspector.NativeUI.record_opened(state, :url, "https://example.com/#{n}")
        end)

      :persistent_term.put({FormDisplay, :native_ui}, state)
      expected = for n <- 6..105, do: %{kind: :url, target: "https://example.com/#{n}"}

      assert Inspector.opened(form) == %{opened: expected}
      assert Inspector.opened(form, clear: true) == %{opened: expected}
      assert Inspector.opened(form) == %{opened: []}
    end

    test "menus list what set_menus installed; menu sends an item's command", %{form: form} do
      lines = ["menu\tFile", "item\tSave\tsave\tprimary-s", "separator"]
      state = GPUI.Inspector.NativeUI.put_menus(GPUI.Inspector.NativeUI.new(), lines)
      :persistent_term.put({FormDisplay, :native_ui}, state)

      assert [%{name: "File", items: [%{label: "Save", command: "save", shortcut: "primary-s"}]}] =
               Inspector.menus(form)

      assert %{command: "save"} = Inspector.menu(form, ["file", "save"])
      assert_received {:display_event, %{type: :command, event: "save"}}

      assert_raise ArgumentError, ~r/no item "Quit" in File; items: "Save"/, fn ->
        Inspector.menu(form, ["File", "Quit"])
      end
    end

    test "dblclick, press with modifiers on a target, and window actions reach the display",
         %{form: form} do
      Inspector.dblclick(form, "agree")
      assert_received {:injected, %{kind: "down", clicks: 1}}
      assert_received {:injected, %{kind: "down", clicks: 2}}

      Inspector.press(form, "s", target: "name", modifiers: ["primary", "shift"])
      assert_received {:injected, %{kind: "focus", key: "name"}}
      assert_received {:injected, %{kind: "key", key: "secondary-shift-s"}}

      Inspector.resize(form, {640, 480})
      assert_received {:injected, %{kind: "resize", x: 640, y: 480}}

      assert %{closed: false} = Inspector.close(form, timeout: 50)
      assert_received {:display_event, %{type: :window_close_request}}
    end

    @tag form: [language: "rust"]
    test "click with option: opens a select and chooses the option, reporting the change",
         %{form: form} do
      :persistent_term.put({FormDisplay, :extra}, [FormDisplay.language_select()])

      assert %{
               value: "zig",
               selected: %{label: "Zig", value: "zig"},
               events: [%{event: "language_changed", value: "zig"}],
               effect: %{assigns_changed: [:language], verdict: "changed state"}
             } = Inspector.click(form, [role: "combobox", name: "Language"], option: "Zig")

      assert %{value: "elixir", effect: %{assigns_changed: [:language]}} =
               GPUI.Inspector.Server.run(form, "click", %{
                 "target" => "language",
                 "option" => "elixir"
               })

      assert Inspector.assigns(form).language == "elixir"

      error =
        assert_raise ArgumentError, fn -> Inspector.click(form, "language", option: "Go") end

      assert error.message =~ ~s|has no option "Go"; options: "Rust" (rust)|

      error = assert_raise ArgumentError, fn -> Inspector.click(form, "save", option: "Zig") end
      assert error.message =~ "is no select, combobox, tabs, or radio group"
    end

    @tag form: [language: "rust"]
    test "a bare click that only opens a select says how to choose in it", %{form: form} do
      :persistent_term.put({FormDisplay, :extra}, [FormDisplay.language_select()])

      assert %{events: [], effect: %{verdict: verdict}} = Inspector.click(form, "language")
      assert verdict =~ ~r/^no .*; a click only opens combobox "Language" #language: click it/
      assert verdict =~ "option: LABEL (--option) or use select_option"
      assert Inspector.assigns(form).language == "rust"
    end

    test "a key recorded held in a field and out of it: the fill, then held repeats",
         %{form: form} do
      space = %{key_observed("space") | text: " "}
      in_name = %{space | focused: %{target: "name", editable: true, value: ""}}

      observed =
        pressed([in_name, held(in_name)], "save", {20, 100}) ++ [held(space), key_up(space)]

      flow = replay!(form, observed)
      assert Enum.map(flow.steps, & &1.cmd) == ~w(fill click press)
      assert Inspector.assigns(form).name == "  "

      # The field took the press; outside it the key only repeats and comes up.
      assert for({kind, "space"} <- injected_keys(), kind =~ "key", do: kind) ==
               ~w(key_repeat key_up)
    end

    @tag form: [language: "rust"]
    test "Down held through choosing in a select: no repeat after the select_option",
         %{form: form} do
      :persistent_term.put({FormDisplay, :extra}, [FormDisplay.language_select()])
      down = key_observed("down")
      select = %{type: :ui_select, value: "rust", precise: false}

      observed =
        [down, held(down)]
        |> pressed("language", {20, 170}, select)
        |> Kernel.++([held(down), held(down)])
        |> pressed(%{"role" => "option", "name" => "Zig"}, {20, 250})
        |> Kernel.++([key_up(down), %{kind: :value, target: "language", value: "zig"}])

      flow = replay!(form, observed)
      assert Enum.map(flow.steps, & &1.cmd) == ~w(press select_option press)
      assert Inspector.assigns(form).language == "zig"
      injected = injected_keys()

      # Down went down and repeated before the select opened, and came up after it chose
      # (its arrows and Enter are the select_option's own): no repeat reopens it.
      assert for({kind, "down"} <- injected, kind in ~w(key_down key_repeat key_up), do: kind) ==
               ~w(key_down key_repeat key_up)

      assert Enum.drop_while(injected, &(&1 != {"key", "enter"})) ==
               [{"key", "enter"}, {"key_up", "down"}]
    end
  end

  describe "endpoint" do
    test "every command has an agent-facing spec with a JSON-Schema object of its arguments" do
      specs = GPUI.Inspector.Server.specs()
      assert Enum.map(specs, & &1.name) == GPUI.Inspector.Server.commands()

      for %{name: name, description: description, args: args} <- specs do
        assert String.length(description) > 20, "#{name} needs a description"
        assert %{"type" => "object", "properties" => properties, "required" => required} = args
        assert required -- Map.keys(properties) == [], "#{name} requires undeclared args"
        assert JSON.decode!(JSON.encode!(args)) == args
      end
    end

    test "selector targets travel as JSON objects", %{runtime: runtime} do
      assert [%{id: "remove-1"}] =
               GPUI.Inspector.Server.run(runtime, "find", %{
                 "query" => %{"role" => "button", "name" => "take apart"}
               })

      assert %{pass: true} =
               GPUI.Inspector.Server.run(runtime, "expect", %{
                 "target" => "grip-0",
                 "visible" => true
               })
    end

    test "commands map onto the inspector; unknown ones raise; values become JSON-safe",
         %{runtime: runtime} do
      assert GPUI.Inspector.Server.run(runtime, "find", %{"query" => "grip"}) |> length() == 1

      assert %{outcome: "cancelled: " <> _} =
               GPUI.Inspector.Server.run(runtime, "drop_files", %{
                 "target" => "files",
                 "paths" => [System.tmp_dir!()],
                 "steps" => 1,
                 "cancel" => true
               })

      assert_received {:injected, %{kind: "file_move"}}
      assert_received {:injected, %{kind: "file_exit"}}

      assert_raise ArgumentError, ~r/unknown command/, fn ->
        GPUI.Inspector.Server.run(runtime, "explode", %{})
      end

      assert GPUI.Inspector.Server.jsonable(%{point: {1, 2}, pid: self(), blob: <<0, 255>>}) ==
               %{point: [1, 2], pid: inspect(self()), blob: "<2 bytes>"}
    end

    test "press holds a key: down, the OS's auto-repeats, then up, from flows and the CLI",
         %{runtime: runtime} do
      started = System.monotonic_time(:millisecond)

      assert %{key: "space", repeats: 2, held_ms: 566} =
               GPUI.Inspector.Server.run(runtime, "press", %{"key" => "space", "repeat" => 2})

      # First repeat after the 500 ms delay, then one every 33 ms; up one interval later.
      assert System.monotonic_time(:millisecond) - started >= 566
      assert injected_kinds() == ~w(key_down key_repeat key_repeat key_up)

      assert %{repeats: 4, held_ms: 600} =
               GPUI.Inspector.Server.run(runtime, "press", %{"key" => "enter", "hold" => 600})

      assert injected_kinds() == ~w(key_down key_repeat key_repeat key_repeat key_repeat key_up)

      # Held shorter than the repeat delay: no repeats.
      assert %{repeats: 0} = Inspector.press(runtime, "a", hold: 100)
      assert injected_kinds() == ~w(key_down key_up)

      assert_raise ArgumentError, ~r/not both/, fn ->
        Inspector.press(runtime, "space", hold: 600, repeat: 2)
      end

      assert_raise ArgumentError, ~r/hold: MS/, fn ->
        Inspector.press(runtime, "space", hold: 0)
      end

      assert injected_kinds() == []
    end

    test "a recorded held key replays held: down, as many auto-repeats, then up",
         %{runtime: runtime} do
      right = key_observed("right")
      replay!(runtime, [right | List.duplicate(held(right), 3)] ++ [key_up(right)])
      assert injected_kinds() == ~w(key_down key_repeat key_repeat key_repeat key_up)
    end

    test "a hold spans presses: release: false leaves the key down, held: true goes on",
         %{runtime: runtime} do
      started = System.monotonic_time(:millisecond)

      # Left down, the press ends at its last repeat.
      assert %{repeats: 1, held_ms: 500} =
               GPUI.Inspector.Server.run(runtime, "press", %{
                 "key" => "right",
                 "repeat" => 1,
                 "release" => false
               })

      assert injected_kinds() == ~w(key_down key_repeat)

      # Repeats every 33 ms from the start, no new key down; up one interval later.
      assert %{repeats: 2, held_ms: 99} =
               GPUI.Inspector.Server.run(runtime, "press", %{
                 "key" => "right",
                 "held" => true,
                 "repeat" => 2
               })

      assert System.monotonic_time(:millisecond) - started >= 500 + 99
      assert injected_kinds() == ~w(key_repeat key_repeat key_up)

      assert %{repeats: 3, held_ms: 100} =
               Inspector.press(runtime, "right", held: true, hold: 100)

      assert injected_kinds() == ~w(key_repeat key_repeat key_repeat key_up)

      # Down with nothing more, then only the release.
      assert %{repeats: 0, held_ms: 0} = Inspector.press(runtime, "right", release: false)
      assert %{repeats: 0, held_ms: 0} = Inspector.press(runtime, "right", held: true)
      assert injected_kinds() == ~w(key_down key_up)

      # At most 60 s a press: 500 + 1803 × 33 ms, or 33 + 1817 × 33 ms going on.
      for opts <- [[repeat: 1804], [held: true, repeat: 1818], [held: true, hold: 60_001]] do
        assert_raise ArgumentError, ~r/within 60000 ms/, fn ->
          Inspector.press(runtime, "right", opts)
        end
      end

      assert_raise ArgumentError, ~r/booleans/, fn ->
        Inspector.press(runtime, "right", release: "no")
      end

      assert injected_kinds() == []
    end

    test "a recorded click during a hold replays inside the hold: one key down, then up",
         %{runtime: runtime} do
      right = key_observed("right")
      repeats = List.duplicate(held(right), 2)

      click =
        for kind <- [:down, :up] do
          %{
            kind: kind,
            point: {345, 105},
            button: "left",
            clicks: 1,
            modifiers: [],
            target: "remove-1",
            position: [5, 5],
            element: %{type: :div, value: nil, precise: false}
          }
        end

      observed = [right | repeats] ++ click ++ repeats ++ [key_up(right)]
      replay!(runtime, observed)
      injected = injected_keys()

      assert Enum.map(injected, &elem(&1, 0)) ==
               ~w(key_down key_repeat key_repeat move down up key_repeat key_repeat key_up)

      # A repeat: false shortcut runs once, as it did.
      assert presses(injected, "right") == live_presses(observed, "right")
      assert presses(injected, "right") == 1
    end

    test "a recorded hold whose keystroke changes replays its repeats as repeats",
         %{runtime: runtime} do
      right = key_observed("right")
      shift_right = %{right | modifiers: ["shift"]}
      observed = [right, held(right), held(shift_right), key_up(shift_right)]
      replay!(runtime, observed)

      assert injected_keys() == [
               {"key_down", "right"},
               {"key_repeat", "right"},
               {"key_repeat", "shift-right"},
               {"key_up", "shift-right"}
             ]

      # Shift+1 types "!" (named so, without the Shift); Shift comes up while 1 stays
      # down: a shortcut on "1" with repeat: false ran for none of the 1s.
      bang = %{key_observed("!") | text: "!"}
      one = %{key_observed("1") | text: "1"}
      observed = [bang, held(one), held(one), key_up(one)]
      replay!(runtime, observed)
      injected = injected_keys()

      assert injected == [
               {"key_down", "!"},
               {"key_repeat", "1"},
               {"key_repeat", "1"},
               {"key_up", "1"}
             ]

      assert presses(injected, "1") == live_presses(observed, "1")
    end

    test "a key recorded coming up under another name replays its key_up",
         %{runtime: runtime} do
      # Ctrl+Shift+= goes down as ctrl-+ (the platform drops the Shift of a shifted
      # symbol); Shift released first, it comes up as ctrl-=. The platform's primary
      # modifier (Cmd on macOS, Ctrl elsewhere) is written `primary` and replays as gpui's
      # `secondary` on every platform.
      primary = Inspector.Recording.new().primary
      plus = %{key_observed("+") | modifiers: [primary]}
      equals_up = %{kind: :key_up, key: "=", modifiers: [primary]}
      replay!(runtime, pressed([plus, equals_up], "remove-1", {345, 105}))

      assert injected_keys() == [
               {"key_down", "secondary-+"},
               {"key_up", "secondary-="},
               {"move", nil},
               {"down", nil},
               {"up", nil}
             ]

      # Shift+1 held, typing "!", Shift released, 1 comes up after a click.
      bang = %{key_observed("!") | text: "!"}
      one_up = %{kind: :key_up, key: "1", modifiers: []}
      replay!(runtime, pressed([bang, held(bang)], "remove-1", {345, 105}) ++ [one_up])

      assert injected_keys() == [
               {"key_down", "!"},
               {"key_repeat", "!"},
               {"move", nil},
               {"down", nil},
               {"up", nil},
               {"key_up", "1"}
             ]
    end
  end

  describe "log" do
    test "keeps what was logged after a mark, filtered by level" do
      GPUI.Inspector.Log.install()
      on_exit(&GPUI.Inspector.Log.uninstall/0)
      mark = GPUI.Inspector.Log.mark()

      require Logger
      Logger.warning("inspector test warning")
      Logger.debug("inspector test debug")
      Logger.flush()

      assert [%{level: :warning, message: "inspector test warning"}] =
               GPUI.Inspector.Log.since(mark, :warning)

      assert GPUI.Inspector.Log.since(GPUI.Inspector.Log.mark(), :debug) == []
    end
  end

  describe "masked inputs" do
    defmodule MaskedDisplay do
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
      defdelegate presentation_capabilities(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate frame_token(display, window_id), to: GPUI.Test.Display

      @impl GPUI.Display
      def inspect_layout(_display, window_id) do
        focused = :persistent_term.get({__MODULE__, :focused}, "password")

        {:ok,
         %{
           window_id: window_id,
           frame: System.unique_integer([:positive, :monotonic]),
           newly_enabled: false,
           width: 400.0,
           height: 300.0,
           elements: [
             %{
               id: nil,
               index: 1,
               tag: "div",
               x: 0.0,
               y: 0.0,
               width: 400.0,
               height: 300.0,
               order: 0,
               features: []
             },
             %{
               id: "password",
               index: 2,
               tag: "ui_input",
               x: 10.0,
               y: 10.0,
               width: 200.0,
               height: 30.0,
               order: 1,
               features: ["focus"],
               focused: focused == "password",
               # Even if a buggy layout ever sent a value, Model must drop it for masked inputs.
               value: "leaked-from-layout"
             }
           ]
         }}
      end

      @impl GPUI.Display
      def inject_input(_display, _window_id, input) do
        runtime = :persistent_term.get({__MODULE__, :runtime})

        case input do
          %{kind: "focus", key: id} ->
            :persistent_term.put({__MODULE__, :focused}, id)

          %{kind: "key", key: "secondary-a"} ->
            :persistent_term.put({__MODULE__, :selected}, true)

          %{kind: "text", key: char} ->
            selected = :persistent_term.get({__MODULE__, :selected}, false)
            :persistent_term.put({__MODULE__, :selected}, false)
            current = if selected, do: "", else: Inspector.assigns(runtime).password
            next = current <> char

            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: next,
              masked: true
            })

          %{kind: "compose_commit", key: text} ->
            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: text,
              masked: true
            })

          _other ->
            :ok
        end

        :ok
      end
    end

    defmodule MaskedView do
      use GPUI.View

      @impl GPUI.View
      def render(assigns) do
        %GPUI.Element{
          type: :div,
          attrs: [],
          children: [
            %GPUI.Element{
              type: :ui_input,
              attrs: [
                id: "password",
                label: "Password",
                value: assigns.password,
                masked: true,
                "phx-change": "pw_changed"
              ]
            }
          ]
        }
      end

      @impl GPUI.View
      def handle_event("pw_changed", params, assigns) do
        send(assigns.test, {:handled_params, params})
        {:noreply, %{assigns | password: params.value}}
      end
    end

    defmodule MaskedApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(args) do
        {:ok, [window("Secret", do: root(MaskedView, args))]}
      end
    end

    setup do
      :persistent_term.put({MaskedDisplay, :focused}, "password")
      :persistent_term.put({MaskedDisplay, :selected}, false)

      runtime =
        start_runtime!(MaskedApp,
          display: MaskedDisplay,
          args: [password: "hunter2", test: self()]
        )

      :persistent_term.put({MaskedDisplay, :runtime}, runtime)
      %{secret_runtime: runtime}
    end

    test "masked values never appear in layout, find, tree, aria_snapshot, expect, events, fill, type or compose",
         %{secret_runtime: runtime} do
      # Reads must never reveal initial or layout secret values.
      refute inspect(Inspector.layout(runtime)) =~ "hunter2"
      refute inspect(Inspector.layout(runtime)) =~ "leaked-from-layout"
      refute inspect(Inspector.find(runtime, "password")) =~ "hunter2"
      refute inspect(Inspector.tree(runtime)) =~ "hunter2"
      refute Inspector.aria_snapshot(runtime).snapshot =~ "hunter2"
      refute inspect(Inspector.aria_snapshot(runtime, format: :tree)) =~ "hunter2"

      # Asserting value on a masked input raises without echoing the expected secret.
      error =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, "password", value: "hunter2", timeout: 50)
        end

      assert Exception.message(error) =~ "masked inputs do not expose their value"
      refute Exception.message(error) =~ "hunter2"

      # fill delivers real text to handle_event/3 without the internal :masked marker,
      # keeps real value in Runtime.events/1, and redacts fill result and Inspector.events/2.
      fill_result = Inspector.fill(runtime, "password", "top-secret")
      assert fill_result.filled == "[masked]"
      refute Map.has_key?(fill_result, :value)
      refute inspect(fill_result) =~ "top-secret"

      assert Enum.all?(
               fill_result.events,
               &(&1.value == "[masked]" and not Map.has_key?(&1, :masked))
             )

      # App handler received real text and NO internal :masked key.
      assert_received {:handled_params, %{event: "pw_changed", value: "top-secret"} = params}
      refute Map.has_key?(params, :masked)
      assert Inspector.assigns(runtime).password == "top-secret"

      # Runtime.events/1 retains real values; Inspector.events/2 redacts them.
      assert Enum.any?(GPUI.Runtime.events(runtime), &(&1.value == "top-secret"))
      inspector_events = Inspector.events(runtime)
      refute inspect(inspector_events) =~ "top-secret"

      assert Enum.all?(
               inspector_events,
               &(&1.value == "[masked]" and not Map.has_key?(&1, :masked))
             )

      # type and compose also redact their return values and events.
      type_result = Inspector.type(runtime, "!")
      assert type_result.typed == "[masked]"
      refute inspect(type_result) =~ "top-secret!"

      compose_result = Inspector.compose(runtime, "password", "秘密", commit: true)
      assert compose_result.composed == "[masked]"
      refute inspect(compose_result) =~ "秘密"
      assert Inspector.assigns(runtime).password == "秘密"
    end

    defmodule TwoInputDisplay do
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
      defdelegate presentation_capabilities(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate frame_token(display, window_id), to: GPUI.Test.Display

      @impl GPUI.Display
      def inspect_layout(_display, window_id) do
        focused = :persistent_term.get({__MODULE__, :focused}, "password")
        window_focus = :persistent_term.get({__MODULE__, :window_focus}, focused != nil)
        runtime = :persistent_term.get({__MODULE__, :runtime})
        username = Inspector.assigns(runtime).username

        {:ok,
         %{
           window_id: window_id,
           frame: System.unique_integer([:positive, :monotonic]),
           newly_enabled: false,
           width: 400.0,
           height: 300.0,
           focus: window_focus,
           elements: [
             %{
               id: nil,
               index: 1,
               tag: "div",
               x: 0.0,
               y: 0.0,
               width: 400.0,
               height: 300.0,
               order: 0,
               features: []
             },
             %{
               id: "username",
               index: 2,
               tag: "ui_input",
               x: 10.0,
               y: 10.0,
               width: 200.0,
               height: 30.0,
               order: 1,
               features: ["focus"],
               focused: focused == "username",
               value: username
             },
             %{
               id: "password",
               index: 3,
               tag: "ui_input",
               x: 10.0,
               y: 50.0,
               width: 200.0,
               height: 30.0,
               order: 2,
               features: ["focus"],
               focused: focused == "password"
             }
           ]
         }}
      end

      @impl GPUI.Display
      def inject_input(_display, _window_id, input) do
        runtime = :persistent_term.get({__MODULE__, :runtime})
        focused = :persistent_term.get({__MODULE__, :focused}, "password")

        case input do
          %{kind: "focus", key: id} ->
            :persistent_term.put({__MODULE__, :focused}, id)

          %{kind: "key", key: "secondary-a"} ->
            :persistent_term.put({__MODULE__, :selected}, true)

          %{kind: "text", key: char} ->
            selected = :persistent_term.get({__MODULE__, :selected}, false)
            :persistent_term.put({__MODULE__, :selected}, false)

            case focused do
              "username" ->
                current = if selected, do: "", else: Inspector.assigns(runtime).username

                GPUI.Runtime.dispatch_event(runtime, %{
                  type: :change,
                  window_id: 1,
                  event: "user_changed",
                  value: current <> char
                })

              "password" ->
                current = if selected, do: "", else: Inspector.assigns(runtime).password

                GPUI.Runtime.dispatch_event(runtime, %{
                  type: :change,
                  window_id: 1,
                  event: "pw_changed",
                  value: current <> char,
                  masked: true
                })

              _unfocused ->
                :ok
            end

          _other ->
            :ok
        end

        :ok
      end
    end

    defmodule AuthStubFake do
      use GPUI.Stub, name: :masked_auth_test, doc: "Test auth stub", scenarios: ["ok"]

      @impl GPUI.Stub
      def init("ok"), do: {:ok, %{}}

      @impl GPUI.Stub
      def handle_call(:check, _args, state), do: {:reply, :ok, state}
    end

    defmodule StubbedMaskedView do
      use GPUI.View

      require GPUI.Stub

      @impl GPUI.View
      def render(assigns) do
        %GPUI.Element{
          type: :div,
          attrs: [],
          children: [
            %GPUI.Element{
              type: :ui_input,
              attrs: [id: "username", value: assigns.username, "phx-change": "user_changed"]
            },
            %GPUI.Element{
              type: :ui_input,
              attrs: [
                id: "password",
                value: assigns.password,
                masked: true,
                "phx-change": "pw_changed"
              ]
            }
          ]
        }
      end

      @impl GPUI.View
      def handle_event("user_changed", %{value: value}, assigns) do
        GPUI.Stub.call(:masked_auth_test, :check, [value], fn -> :ok end)
        {:noreply, %{assigns | username: value}}
      end

      def handle_event("pw_changed", %{value: value}, assigns) do
        GPUI.Stub.call(:masked_auth_test, :check, [value], fn -> :ok end)
        {:noreply, %{assigns | password: value}}
      end
    end

    defmodule StubbedMaskedApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args),
        do: {:ok, [window("StubAuth", do: root(StubbedMaskedView, username: "", password: ""))]}
    end

    test "target_masking/3 classifies plain, masked, press and unknown targets and fails closed" do
      :persistent_term.put({TwoInputDisplay, :focused}, "password")
      :persistent_term.put({TwoInputDisplay, :window_focus}, true)
      :persistent_term.put({TwoInputDisplay, :selected}, false)
      runtime = start_runtime!(StubbedMaskedApp, display: TwoInputDisplay)
      :persistent_term.put({TwoInputDisplay, :runtime}, runtime)

      assert Inspector.target_masking(runtime, "fill", %{"target" => "username"}) == :plain

      assert Inspector.target_masking(runtime, "fill", %{"target" => "password"}) ==
               {:masked, "password"}

      # Text-producing press on masked focus is masked; navigation/submit/shortcuts stay plain.
      assert Inspector.target_masking(runtime, "press", %{"key" => "a"}) == {:masked, "password"}

      assert Inspector.target_masking(runtime, "press", %{"key" => "alt-g"}) ==
               {:masked, "password"}

      assert Inspector.target_masking(runtime, "press", %{"key" => "enter"}) == :plain
      assert Inspector.target_masking(runtime, "press", %{"key" => "primary-s"}) == :plain

      press_masked = Inspector.press(runtime, "a")
      assert press_masked.key == "[masked]"
      assert press_masked.masked == true

      press_enter = Inspector.press(runtime, "enter")
      assert press_enter.key == "enter"
      refute Map.has_key?(press_enter, :masked)

      # Unresolved target and ambiguous target both return :unknown.
      assert Inspector.target_masking(runtime, "fill", %{"target" => "missing-input"}) == :unknown

      assert Inspector.target_masking(runtime, "fill", %{"target" => %{"role" => "textbox"}}) ==
               :unknown

      # `expect` with value on an unknown target redacts the expected value in its error.
      err =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, "missing-input", [value: "do-not-leak"], timeout: 50)
        end

      refute Exception.message(err) =~ "do-not-leak"
      assert Exception.message(err) =~ "[masked]"

      # Nothing focused in the window (`focus: false`) is plain; `type` keeps its text.
      :persistent_term.put({TwoInputDisplay, :focused}, nil)
      :persistent_term.put({TwoInputDisplay, :window_focus}, false)
      assert Inspector.target_masking(runtime, "type", %{}) == :plain
      plain_unfocused = Inspector.type(runtime, "unfocused-plain")
      assert plain_unfocused.typed == "unfocused-plain"
      refute Map.has_key?(plain_unfocused, :masked)

      # Something unrecorded has focus (`focus: true`, no focused element) fails closed.
      :persistent_term.put({TwoInputDisplay, :window_focus}, true)
      assert Inspector.target_masking(runtime, "type", %{}) == :unknown
      type_result = Inspector.type(runtime, "unrecorded-focus-secret")
      assert type_result.typed == "[masked]"
      assert type_result.masked == true
      refute inspect(type_result) =~ "unrecorded-focus-secret"
    end

    test "callback failures sanitize stacktraces for masked events only" do
      defmodule CrashingMaskedView do
        use GPUI.View

        @impl GPUI.View
        def render(assigns) do
          %GPUI.Element{
            type: :div,
            attrs: [],
            children: [
              %GPUI.Element{
                type: :ui_input,
                attrs: [
                  id: "pw",
                  value: assigns.pw,
                  masked: true,
                  "phx-change": "pw_changed"
                ]
              }
            ]
          }
        end

        @impl GPUI.View
        def handle_event("pw_changed", %{value: "only-expected"}, assigns),
          do: {:noreply, %{assigns | pw: "only-expected"}}

        def handle_event("pw_match", %{value: value}, assigns) do
          "never-matches" = value
          {:noreply, assigns}
        end

        # Holds part of the text only, and a term that is no proper list.
        def handle_event("pw_part", %{value: value}, _assigns),
          do: throw([String.slice(value, 0, 6) | :improper])

        # Fails inside an anonymous fun ({fun, args, loc} stacktrace frame).
        def handle_event("pw_fun", %{value: value}, assigns) do
          check = fn "expected-only" -> :ok end
          check.(value)
          {:noreply, assigns}
        end
      end

      defmodule CrashingMaskedApp do
        use GPUI.Application

        @impl GPUI.Application
        def mount(_args), do: {:ok, [window("Crash", do: root(CrashingMaskedView, pw: ""))]}
      end

      runtime = start_runtime!(CrashingMaskedApp, display: GPUI.Test.Display)

      masked_log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _handled, _snapshot} =
            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: "masked-clause-secret",
              masked: true
            })

          {:ok, _handled, _snapshot} =
            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_match",
              value: "masked-match-secret",
              masked: true
            })

          {:ok, _handled, _snapshot} =
            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_part",
              value: "hunter2",
              masked: true
            })

          {:ok, _handled, _snapshot} =
            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_fun",
              value: "fun-frame-secret",
              masked: true
            })
        end)

      # Still says what failed and where.
      assert masked_log =~ "FunctionClauseError"
      assert masked_log =~ "MatchError"
      assert masked_log =~ "inspector_test.exs"
      refute masked_log =~ "hunter"
      refute masked_log =~ "masked-clause-secret"
      refute masked_log =~ "masked-match-secret"
      refute masked_log =~ "fun-frame-secret"
      refute inspect(Inspector.events(runtime)) =~ "masked-clause-secret"
      refute inspect(Inspector.events(runtime)) =~ "masked-match-secret"
      refute inspect(Inspector.events(runtime)) =~ "fun-frame-secret"

      # Ordinary (non-masked) callback failures still keep their argument values.
      plain_log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _handled, _snapshot} =
            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: "visible-plain-arg"
            })
        end)

      assert plain_log =~ "visible-plain-arg"
    end

    test "render failures after a masked event scrub assigns and details from logs" do
      defmodule CrashingRenderView do
        use GPUI.View

        @impl GPUI.View
        def render(%{pw: ""} = assigns) do
          %GPUI.Element{
            type: :div,
            attrs: [],
            children: [
              %GPUI.Element{
                type: :ui_input,
                attrs: [id: "pw", value: assigns.pw, masked: true, "phx-change": "pw_changed"]
              }
            ]
          }
        end

        def render(%{pw: "render-crash-boom"} = _assigns),
          do: raise("unexpected render value: render-crash-boom")

        @impl GPUI.View
        def handle_event("pw_changed", %{value: value}, assigns),
          do: {:noreply, %{assigns | pw: value}}
      end

      defmodule CrashingRenderApp do
        use GPUI.Application

        @impl GPUI.Application
        def mount(_args), do: {:ok, [window("RenderCrash", do: root(CrashingRenderView, pw: ""))]}
      end

      runtime = start_runtime!(CrashingRenderApp, display: GPUI.Test.Display)

      # Both a FunctionClauseError in render/1 (assigns in top stacktrace frame) and a
      # raised error carrying the password must be scrubbed after a masked event.
      masked_log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _} =
            GPUI.Runtime.inject_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: "masked-render-clause-pw",
              masked: true
            })

          assert {:error, {:render_failed, %RuntimeError{}, _stack}} =
                   GPUI.Runtime.drain_events(runtime)

          {:ok, _} =
            GPUI.Runtime.inject_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: "render-crash-boom",
              masked: true
            })

          assert {:error, {:render_failed, %RuntimeError{}, _stack}} =
                   GPUI.Runtime.drain_events(runtime)
        end)

      assert masked_log =~ "FunctionClauseError"
      assert masked_log =~ "RuntimeError"
      refute masked_log =~ "masked-render-clause-pw"
      refute masked_log =~ "render-crash-boom"

      # A render failure after an ordinary (non-masked) event still keeps its details.
      plain_log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _} =
            GPUI.Runtime.inject_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: "plain-render-clause-val"
            })

          assert {:error, {:render_failed, _reason, _stack}} =
                   GPUI.Runtime.drain_events(runtime)
        end)

      assert plain_log =~ "plain-render-clause-val"
    end

    test "actions on masked targets blank stub_calls args while plain targets keep them" do
      if GPUI.Stub.running?() do
        GPUI.Stub.register(AuthStubFake)
        on_exit(fn -> GPUI.Stub.unregister(:masked_auth_test) end)
      else
        start_supervised!({GPUI.Stub, enabled: true, fakes: [AuthStubFake]})
      end

      GPUI.Stub.enable(:masked_auth_test, "ok")
      :persistent_term.put({TwoInputDisplay, :focused}, "password")
      :persistent_term.put({TwoInputDisplay, :window_focus}, true)
      :persistent_term.put({TwoInputDisplay, :selected}, false)
      runtime = start_runtime!(StubbedMaskedApp, display: TwoInputDisplay)
      :persistent_term.put({TwoInputDisplay, :runtime}, runtime)

      masked_result = Inspector.fill(runtime, "password", "stub-secret")

      assert [%{name: :masked_auth_test, fun: :check, args: "[masked]"} | _] =
               masked_result.effect.stub_calls

      refute inspect(masked_result) =~ "stub-secret"

      plain_result = Inspector.fill(runtime, "username", "ada")

      assert Enum.any?(plain_result.effect.stub_calls, fn call ->
               call.name == :masked_auth_test and call.fun == :check and call.args == ["ada"]
             end)
    end
  end

  describe "nested dialogs and dialog identity" do
    alias GPUI.Inspector.{A11y, Model}

    defmodule DialogLayoutDisplay do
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
      defdelegate presentation_capabilities(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate frame_token(display, window_id), to: GPUI.Test.Display

      @impl GPUI.Display
      def inspect_layout(_display, _window_id),
        do: {:ok, :persistent_term.get({__MODULE__, :layout})}
    end

    defmodule DialogsView do
      use GPUI.View

      @impl GPUI.View
      def render(_assigns) do
        %GPUI.Element{
          type: :div,
          attrs: [],
          children: [
            # Closed trigger-only dialog (no `open: false` attr, not laid out).
            %GPUI.Element{
              type: :ui_dialog,
              attrs: [id: "closed-trigger-dialog", title: "Closed"],
              children: [
                %GPUI.Element{
                  type: :ui_dialog_trigger,
                  attrs: [],
                  children: [
                    %GPUI.Element{
                      type: :ui_button,
                      attrs: [id: "open-closed", label: "Open Closed", "phx-click": "open"]
                    }
                  ]
                },
                %GPUI.Element{
                  type: :ui_dialog_content,
                  attrs: [],
                  children: [
                    %GPUI.Element{
                      type: :ui_button,
                      attrs: [id: "closed-ok", label: "Never shown", "phx-click": "ok"]
                    }
                  ]
                }
              ]
            },
            # Open trigger-opened dialog (laid out in model.dialogs).
            %GPUI.Element{
              type: :ui_dialog,
              attrs: [id: "open-dialog", title: "Settings"],
              children: [
                %GPUI.Element{
                  type: :ui_dialog_trigger,
                  attrs: [],
                  children: [
                    %GPUI.Element{
                      type: :ui_button,
                      attrs: [id: "open-settings", label: "Open Settings", "phx-click": "open_s"]
                    }
                  ]
                },
                %GPUI.Element{
                  type: :ui_dialog_content,
                  attrs: [],
                  children: [
                    %GPUI.Element{
                      type: :ui_button,
                      attrs: [id: "save-settings", label: "Save", "phx-click": "save_s"]
                    }
                  ]
                }
              ]
            }
          ]
        }
      end
    end

    defmodule DialogsApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args), do: {:ok, [window("Dialogs", do: root(DialogsView, %{}))]}
    end

    test "Inspector.dialogs/2 uses laid-out model.dialogs when layout is available" do
      # Tree indices (0 is :viewport):
      # 1: root div
      # 2: closed-trigger-dialog, 3: trigger, 4: open-closed, 5: content, 6: closed-ok
      # 7: open-dialog, 8: trigger, 9: open-settings, 10: content, 11: save-settings
      :persistent_term.put({DialogLayoutDisplay, :layout}, %{
        frame: 1,
        width: 400.0,
        height: 300.0,
        elements: [
          %{
            id: "open-dialog",
            index: 7,
            tag: "ui_dialog",
            x: 50.0,
            y: 50.0,
            width: 240.0,
            height: 160.0,
            order: 1,
            features: []
          },
          %{
            id: "save-settings",
            index: 11,
            tag: "ui_button",
            x: 80.0,
            y: 120.0,
            width: 80.0,
            height: 30.0,
            order: 2,
            features: ["click", "focus"]
          }
        ]
      })

      runtime = start_runtime!(DialogsApp, display: DialogLayoutDisplay)

      assert [
               %{
                 id: "open-dialog",
                 title: "Settings",
                 buttons: [%{id: "save-settings", label: "Save"}]
               }
             ] = Inspector.dialogs(runtime)
    end

    test "open dialogs come from laid-out ui_dialog elements in paint order, not attrs[:open]" do
      tree = %GPUI.Element{
        type: :div,
        attrs: %{},
        children: [
          %GPUI.Element{type: :button, attrs: %{id: "behind", label: "Behind"}},
          %GPUI.Element{
            type: :ui_dialog,
            attrs: %{id: "outer", title: "Outer", open: true},
            children: [
              %GPUI.Element{
                type: :ui_dialog_content,
                attrs: %{},
                children: [
                  %GPUI.Element{type: :ui_button, attrs: %{id: "outer-ok", label: "Outer OK"}},
                  %GPUI.Element{
                    type: :ui_dialog,
                    attrs: %{id: "inner", title: "Inner", open: true},
                    children: [
                      %GPUI.Element{
                        type: :ui_dialog_content,
                        attrs: %{},
                        children: [
                          %GPUI.Element{
                            type: :ui_button,
                            attrs: %{id: "inner-ok", label: "Inner OK"}
                          }
                        ]
                      }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }

      # Pre-order positions:
      # 0: root div, 1: behind, 2: outer dialog, 3: outer content, 4: outer-ok,
      # 5: inner dialog, 6: inner content, 7: inner-ok
      el = fn id, index, tag, order, extra ->
        Map.merge(
          %{
            id: id,
            index: index,
            tag: tag,
            x: 10.0,
            y: 10.0,
            width: 100.0,
            height: 30.0,
            order: order,
            features: ["click", "focus"]
          },
          extra
        )
      end

      # Neither dialog laid out yet (even though attrs[:open] is true): no open dialogs.
      empty_layout = %{
        frame: 1,
        width: 400.0,
        height: 300.0,
        elements: [el.("behind", 1, "button", 0, %{})]
      }

      not_laid_out = Model.build(empty_layout, tree)
      assert not_laid_out.dialogs == []
      assert A11y.modal(not_laid_out) == nil

      # Both outer and inner dialogs laid out in paint order, each with its close button
      # (non-overlapping rects so `covering` checks the modal barrier, not a button on top).
      nested_layout = %{
        frame: 2,
        width: 400.0,
        height: 300.0,
        elements: [
          el.("behind", 1, "button", 0, %{x: 10.0, y: 10.0}),
          el.("outer", 2, "ui_dialog", 1, %{
            x: 50.0,
            y: 50.0,
            width: 300.0,
            height: 200.0,
            features: []
          }),
          el.("outer-ok", 4, "ui_button", 2, %{x: 60.0, y: 60.0}),
          el.("outer-close", 0, "dialog_close", 3, %{
            owner: 2,
            x: 320.0,
            y: 55.0,
            width: 20.0,
            height: 20.0
          }),
          el.("inner", 5, "ui_dialog", 4, %{
            x: 100.0,
            y: 100.0,
            width: 200.0,
            height: 120.0,
            features: []
          }),
          el.("inner-ok", 7, "ui_button", 5, %{x: 120.0, y: 140.0}),
          el.("inner-close", 0, "dialog_close", 6, %{
            owner: 5,
            x: 270.0,
            y: 105.0,
            width: 20.0,
            height: 20.0
          })
        ]
      }

      nested = Model.build(nested_layout, tree)
      assert nested.dialogs == [2, 5]
      assert %{id: "inner", title: "Inner", start: %{id: "inner-ok"}} = A11y.modal(nested)

      inner_ok = Enum.find(nested.elements, &(&1.id == "inner-ok"))
      inner_close = Enum.find(nested.elements, &(&1.id == "inner-close"))
      outer_ok = Enum.find(nested.elements, &(&1.id == "outer-ok"))
      behind = Enum.find(nested.elements, &(&1.id == "behind"))

      assert Model.in_dialog?(nested, inner_ok)
      assert Model.in_dialog?(nested, inner_close)
      refute Model.in_dialog?(nested, outer_ok)
      refute Model.in_dialog?(nested, behind)

      # Elements behind the inner dialog are covered by the inner dialog.
      assert %{id: "inner", role: "dialog"} = Model.covering(nested, behind, {50.0, 20.0})
      assert %{id: "inner", role: "dialog"} = Model.covering(nested, outer_ok, {80.0, 70.0})
    end
  end
end
