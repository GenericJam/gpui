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
        element(nil, 1, "div", {0, 0, 400, 300}, 0, ["scroll"]),
        element(nil, 3, "text", {10, 0, 80, 20}, 1, [], text: "Pages"),
        element("row-0", 4, "div", {0, 20, 400, 60}, 2, ["drop_target"]),
        element("grip-0", 5, "div", {10, 30, 20, 40}, 3, ["drag_source"], label: "Drag page 1"),
        element("remove-1", 7, "div", {300, 90, 90, 30}, 4, ["click"]),
        element(nil, 8, "text", {310, 95, 70, 20}, 5, [], text: "Take apart")
      ]

      {:ok,
       %{
         window_id: window_id,
         frame: 7,
         newly_enabled: false,
         width: 400.0,
         height: 300.0,
         elements: elements
       }}
    end

    @impl GPUI.Display
    def inject_input(_display, _window_id, input) do
      send(:persistent_term.get({__MODULE__, :owner}), {:injected, input})
      :ok
    end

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
        role: nil,
        label: extra[:label],
        text: extra[:text]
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
    assert Enum.map(Inspector.find(runtime, "take a"), & &1.text) == ["Take apart"]
  end

  test "waiting for something that never appears times out with a reason", %{runtime: runtime} do
    assert Inspector.wait_for(runtime, "grip").found |> length() == 1

    assert_raise ArgumentError, ~r/timed out waiting for "nowhere" to appear/, fn ->
      Inspector.wait_for(runtime, "nowhere", timeout: 150)
    end
  end

  describe "endpoint" do
    test "commands map onto the inspector; unknown ones raise; values become JSON-safe",
         %{runtime: runtime} do
      assert GPUI.Inspector.Server.run(runtime, "find", %{"query" => "grip"}) |> length() == 1

      assert_raise ArgumentError, ~r/unknown command/, fn ->
        GPUI.Inspector.Server.run(runtime, "explode", %{})
      end

      assert GPUI.Inspector.Server.jsonable(%{point: {1, 2}, pid: self(), blob: <<0, 255>>}) ==
               %{point: [1, 2], pid: inspect(self()), blob: "<2 bytes>"}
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
end
