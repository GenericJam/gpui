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
    def inspect_layout(_display, window_id) do
      elements = [
        element("list", 0, 0, 400, 300, 0, ["scroll"]),
        element("row-0", 0, 0, 400, 60, 1, ["drop_target"]),
        element("grip-0", 10, 10, 20, 40, 2, ["drag_source"], "Drag page 1"),
        element("row-1", 0, 60, 400, 60, 3, ["drop_target"]),
        element("remove-1", 360, 70, 30, 30, 4, ["click"], "Take page 2 out")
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

    defp element(id, x, y, w, h, order, features, label \\ nil),
      do: %{
        id: id,
        tag: "div",
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: order,
        features: features,
        role: nil,
        label: label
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
      </div>
      """
    end
  end

  defmodule ListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args),
      do:
        {:ok,
         [
           window "List" do
             root(ListView, title: "Pages")
           end
         ]}
  end

  setup do
    :persistent_term.put({LayoutDisplay, :owner}, self())
    %{runtime: start_runtime!(ListApp, display: LayoutDisplay)}
  end

  test "under a point: topmost first, and per interaction the element that would take it",
       %{runtime: runtime} do
    hit = Inspector.at(runtime, {20, 20})

    assert hit.top == "grip-0"
    assert Enum.map(hit.stack, & &1.id) == ["grip-0", "row-0", "list"]

    assert hit.handlers == %{
             "drag_source" => "grip-0",
             "drop_target" => "row-0",
             "scroll" => "list"
           }

    # The edge between two rows belongs to the lower one (right/bottom edges are open).
    assert Inspector.at(runtime, {200, 60}).handlers["drop_target"] == "row-1"
    assert Inspector.at(runtime, {500, 20}).stack == []
  end

  test "a click goes to the centre of its target, found by id or by label", %{runtime: runtime} do
    by_label = Inspector.click(runtime, "Take page 2 out")
    assert by_label.point == [375.0, 85.0]
    assert by_label.hit.handlers["click"] == "remove-1"

    assert_received {:injected, %{kind: "move", x: 375.0, y: 85.0}}
    assert_received {:injected, %{kind: "down", button: "left"}}
    assert_received {:injected, %{kind: "up", button: "left"}}

    assert Inspector.click(runtime, "grip-0").point == [20.0, 30.0]

    assert_raise ArgumentError, ~r/no laid-out element/, fn ->
      Inspector.click(runtime, "nowhere")
    end
  end

  test "a drag presses at the source, moves with the button held and releases at the target",
       %{runtime: runtime} do
    result = Inspector.drag(runtime, "grip-0", {200, 90}, steps: 2)

    assert_received {:injected, %{kind: "down", x: 20.0, y: 30.0}}
    assert_received {:injected, %{kind: "move", x: 110.0, y: 60.0, button: "left"}}
    assert_received {:injected, %{kind: "move", x: 200.0, y: 90.0, button: "left"}}
    assert_received {:injected, %{kind: "up", x: 200.0, y: 90.0}}

    # Nothing natively answered, so no item_drag_start came back: the outcome says the
    # press found the drag source but no drag began.
    assert result.outcome == "no drag started from grip-0 (no item_drag_start event)"
    assert result.end_hit.handlers["drop_target"] == "row-1"

    assert Inspector.drag(runtime, {200, 200}, {200, 20}).outcome =~
             "nothing under the press is a drag source"
  end

  test "the tree keeps identified, labelled, eventful and text nodes, with their bounds",
       %{runtime: runtime} do
    tree = Inspector.tree(runtime)

    assert [%{text: "Pages"}, row] = tree
    assert %{id: "row-0", events: %{"item-drop" => "dropped"}, bounds: %{x: +0.0}} = row

    assert [%{id: "grip-0", drag_id: "page-0", label: "Drag page 1", features: ["drag_source"]}] =
             row.children
  end

  test "find matches ids and labels, case-insensitive", %{runtime: runtime} do
    assert Enum.map(Inspector.find(runtime, "ROW"), & &1.id) == ["row-0", "row-1"]
    assert Enum.map(Inspector.find(runtime, "take page"), & &1.id) == ["remove-1"]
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
end
