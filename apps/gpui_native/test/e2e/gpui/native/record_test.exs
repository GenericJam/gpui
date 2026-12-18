defmodule GPUI.Native.RecordE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.Flow
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # A shopping list: a text input for the item, a button adding it, and a checkbox.
  defmodule ListView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <text_input id="item" class="w-[220px] h-[28px]" value={assigns.item} placeholder="Item" phx-change="typed" />
        <div id="add" accessibility_role="button" phx-click="add" class="w-[120px] h-[32px] bg-blue-700 text-white">
          <text>Add</text>
        </div>
        <div id="done" accessibility_role="checkbox" accessibility_label="Done" phx-click="toggle" class="w-[120px] h-[24px] bg-slate-200">
          <text>Done</text>
        </div>
        <text id="items">{Enum.join(assigns.items, ", ")}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("typed", %{value: item}, assigns), do: {:noreply, %{assigns | item: item}}

    def handle_event("add", _event, assigns),
      do: {:noreply, %{assigns | items: assigns.items ++ [assigns.item]}}

    def handle_event("toggle", _event, assigns), do: {:noreply, %{assigns | done: !assigns.done}}
  end

  defmodule ListApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      {:ok,
       [
         window args.title do
           size(360, 240)
           root(ListView, item: "", items: [], done: false)
         end
       ]}
    end
  end

  test "a person's clicks and typing record as a flow that replays to the same state", %{
    desktop: desktop
  } do
    Desktop.require_capability!(desktop, :synthetic_input)
    title = "GPUI Record E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: ListApp, args: %{title: title})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    {:ok, recorder} = Inspector.record_start(runtime, name: "add milk")

    Desktop.click!(desktop, window, at: center(runtime, "item"))
    Desktop.type!(desktop, window, "Milkk")
    Desktop.press!(desktop, window, "BackSpace")
    assert %{pass: true} = Inspector.expect(runtime, "item", value: "Milk")
    Desktop.click!(desktop, window, at: center(runtime, "add"))
    Desktop.click!(desktop, window, at: center(runtime, "done"))
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:done], equals: true)

    %{name: "add milk", steps: steps} = Inspector.record_stop(recorder)

    assert steps == [
             %{"cmd" => "click", "args" => %{"target" => "item"}},
             %{"cmd" => "fill", "args" => %{"target" => "item", "text" => "Milk"}},
             %{"cmd" => "click", "args" => %{"target" => "add"}},
             %{"cmd" => "click", "args" => %{"target" => "done"}}
           ]

    recorded = assigns(runtime)
    assert %{items: ["Milk"], done: true} = recorded

    replay = start_runtime!(desktop, app: ListApp, args: %{title: title <> " replay"})
    Desktop.await_frame!(desktop, replay, 1, Desktop.window!(desktop, title <> " replay"))
    {:ok, flow} = Flow.parse(steps, "add milk")

    assert %{passed: true, executed: 4} = Flow.run(replay, flow, health: false)
    assert assigns(replay) == recorded
  end

  # A name field that Enter saves and closes, as a rename dialog does.
  defmodule NameView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(%{editing: true} = assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.input id="name" label="Name" value={assigns.name} phx-change="typed" phx-submit="save" />
      </div>
      """
    end

    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <text id="saved">{assigns.saved}</text>
      </div>
      """
    end

    # Slow to take each change, as a view doing work per keystroke: what it renders lags
    # behind the keys, and Enter arrives before it has caught up.
    @impl GPUI.View
    def handle_event("typed", %{value: name}, assigns) do
      Process.sleep(80)
      {:noreply, %{assigns | name: name}}
    end

    def handle_event("save", %{value: name}, assigns),
      do: {:noreply, %{assigns | saved: name, editing: false}}

    @impl GPUI.View
    def handle_info({:name, name}, assigns), do: {:noreply, %{assigns | name: name}}
  end

  defmodule NameApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      {:ok,
       [
         window args.title do
           size(360, 160)
           root(NameView, name: "", saved: "", editing: true)
         end
       ]}
    end
  end

  test "Enter right after typing records the text the field ended up with", %{desktop: desktop} do
    Desktop.require_capability!(desktop, :synthetic_input)
    title = "GPUI Record Enter E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: NameApp, args: %{title: title})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    {:ok, recorder} = Inspector.record_start(runtime, name: "rename")

    Desktop.click!(desktop, window, at: center(runtime, "name"))
    Desktop.type!(desktop, window, "Rent note")
    Desktop.press!(desktop, window, "Return")
    assert %{pass: true} = Inspector.expect(runtime, "saved", text: "Rent note")

    assert %{steps: steps} = Inspector.record_stop(recorder)

    assert steps == [
             %{"cmd" => "click", "args" => %{"target" => "name"}},
             %{"cmd" => "fill", "args" => %{"target" => "name", "text" => "Rent note"}},
             %{"cmd" => "press", "args" => %{"key" => "enter"}}
           ]
  end

  test "the inspector reads the text the view sets in a field without the focus", %{
    desktop: desktop
  } do
    title = "GPUI Record Value E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: NameApp, args: %{title: title})
    Desktop.await_frame!(desktop, runtime, 1, Desktop.window!(desktop, title))

    Inspector.fill(runtime, "name", "A")
    Inspector.blur(runtime)
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, 1, {:name, "B"})

    assert %{pass: true} = Inspector.expect(runtime, "name", value: "B")
  end

  test "input the inspector sends is not recorded", %{desktop: desktop} do
    title = "GPUI Record Simulated E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: ListApp, args: %{title: title})
    Desktop.await_frame!(desktop, runtime, 1, Desktop.window!(desktop, title))

    {:ok, recorder} = Inspector.record_start(runtime)
    Inspector.click(runtime, "add")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:items], equals: [""])

    assert %{steps: []} = Inspector.record_stop(recorder)
  end

  defp center(runtime, id) do
    [element] = Inspector.find(runtime, %{test_id: id})
    {element.x + element.width / 2, element.y + element.height / 2}
  end

  defp assigns(runtime) do
    %{windows: [%{root: %{assigns: assigns}}]} = GPUI.Runtime.snapshot!(runtime)
    assigns
  end
end
