defmodule GPUI.Inspector.EnvironmentTest do
  # The fake display reports environment requests to the test through one shared owner.
  use GPUI.Test, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Flow, Server}

  # The in-memory test display with environment control that reports each request.
  defmodule EnvironmentDisplay do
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
    def environment(_display, request) do
      send(:persistent_term.get({__MODULE__, :owner}), {:environment, request})
      {:ok, reply(request)}
    end

    # The app's UI scale follows the system's text size only when the test says so.
    defp reply(:ui_scale), do: %{ui_scale: 1.5, system: following?()}
    defp reply({:ui_scale, _scale}), do: %{ui_scale: 1.5, system: following?()}
    defp reply(:text_scale), do: %{text_scale: 1.25, simulated: true}
    defp reply({:text_scale, _scale}), do: %{text_scale: 1.25, simulated: true}
    defp reply(:appearance), do: %{appearance: :dark, simulated: true}
    defp reply({:appearance, _mode}), do: %{appearance: :dark, simulated: true}
    defp reply({:clipboard, _request}), do: %{text: "copied"}

    defp following?, do: :persistent_term.get({__MODULE__, :system}, false)
  end

  # A display whose focused text field copies on the copy shortcut, as a native one does:
  # onto the clipboard, without an event for the app.
  defmodule CopyingDisplay do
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
    def inject_input(_display, _window_id, %{kind: "key", key: "secondary-c"}) do
      :persistent_term.put({__MODULE__, :clipboard}, "Ada Lovelace")
    end

    def inject_input(_display, _window_id, _input), do: :ok

    @impl GPUI.Display
    def environment(_display, {:clipboard, :get}),
      do: {:ok, %{text: :persistent_term.get({__MODULE__, :clipboard}, nil)}}
  end

  defmodule ScaleView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns), do: ~GPUI"<text>{inspect(assigns.scales)}</text>"

    @impl GPUI.View
    def handle_info({:ui_scale, scale}, assigns),
      do: {:noreply, %{assigns | scales: assigns.scales ++ [scale]}}
  end

  defmodule ScaleApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("Environment", do: root(ScaleView, scales: []))]}
  end

  setup do
    :persistent_term.put({EnvironmentDisplay, :owner}, self())
    :persistent_term.erase({CopyingDisplay, :clipboard})
    :persistent_term.erase({EnvironmentDisplay, :system})
    :ok
  end

  test "a shortcut that copies says so, though the app heard nothing" do
    runtime = start_runtime!(ScaleApp, display: CopyingDisplay)

    assert %{events: [], effect: %{verdict: "copied to the clipboard"}} =
             Inspector.press(runtime, "primary-c")

    # Copying what the clipboard already holds changes nothing to see.
    assert %{effect: %{verdict: "no effect: nothing handled"}} =
             Inspector.press(runtime, "primary-c")
  end

  test "the endpoint's arguments become the display's requests" do
    runtime = start_runtime!(ScaleApp, display: EnvironmentDisplay)

    assert %{ui_scale: 1.5, system: false} = Server.run(runtime, "ui_scale", %{})
    assert_received {:environment, :ui_scale}
    Server.run(runtime, "ui_scale", %{"scale" => 2})
    assert_received {:environment, {:ui_scale, 2}}
    Server.run(runtime, "ui_scale", %{"scale" => "system"})
    assert_received {:environment, {:ui_scale, :system}}

    # A text size change reports the app's UI scale after it too.
    assert %{text_scale: 1.25, simulated: true, ui_scale: 1.5, system: false} =
             Server.run(runtime, "text_scale", %{"scale" => 1.25})

    assert_received {:environment, {:text_scale, 1.25}}
    Server.run(runtime, "text_scale", %{"scale" => "system"})
    assert_received {:environment, {:text_scale, :system}}

    assert %{appearance: :dark} = Server.run(runtime, "appearance", %{"mode" => "dark"})
    assert_received {:environment, {:appearance, :dark}}
    Server.run(runtime, "appearance", %{"mode" => "system"})
    assert_received {:environment, {:appearance, :system}}
    Server.run(runtime, "appearance", %{})
    assert_received {:environment, :appearance}

    assert %{text: "copied"} = Server.run(runtime, "clipboard", %{})
    assert_received {:environment, {:clipboard, :get}}
    Server.run(runtime, "clipboard", %{"set" => "Grace"})
    assert_received {:environment, {:clipboard, {:set, "Grace"}}}
    Server.run(runtime, "clipboard", %{"clear" => true})
    assert_received {:environment, {:clipboard, :clear}}

    assert_raise ArgumentError, ~r/positive number or "system"/, fn ->
      Server.run(runtime, "text_scale", %{"scale" => 0})
    end

    assert_raise ArgumentError, ~r/light, dark or system/, fn ->
      Server.run(runtime, "appearance", %{"mode" => "sepia"})
    end
  end

  test "a text size an app's fixed UI scale doesn't follow says it changes nothing there" do
    runtime = start_runtime!(ScaleApp, display: EnvironmentDisplay)

    assert %{system: false, note: note} = Server.run(runtime, "text_scale", %{"scale" => 1.5})
    assert note =~ "ui_scale isn't :system" and note =~ "use ui_scale"
    assert %{note: ^note} = Inspector.text_scale(runtime)

    # Following the system, the app lays out at the new text size: nothing to warn about.
    :persistent_term.put({EnvironmentDisplay, :system}, true)
    refute Map.has_key?(Server.run(runtime, "text_scale", %{"scale" => 1.5}), :note)
  end

  test "a window's root view hears a change of its display's UI scale" do
    runtime = start_runtime!(ScaleApp, display: EnvironmentDisplay)
    [%{id: window_id}] = GPUI.Runtime.windows(runtime)

    assert {:ok, _handled, _snapshot} =
             GPUI.Runtime.dispatch_event(runtime, %{
               type: :ui_scale,
               window_id: window_id,
               value: 1.5
             })

    assert [%{root: {ScaleView, %{scales: [1.5]}}}] = GPUI.Runtime.windows(runtime)

    # A scale that isn't one doesn't reach the view.
    assert {:ok, %{error: {:invalid_event, :value}}, _snapshot} =
             GPUI.Runtime.dispatch_event(runtime, %{
               type: :ui_scale,
               window_id: window_id,
               value: 0
             })

    assert [%{root: {ScaleView, %{scales: [1.5]}}}] = GPUI.Runtime.windows(runtime)
  end

  test "a trace's flow replays environment changes, not reads" do
    assert Flow.replayable?("ui_scale", %{"scale" => 1.5})
    assert Flow.replayable?("text_scale", %{"scale" => "system"})
    assert Flow.replayable?("appearance", %{"mode" => "dark"})
    assert Flow.replayable?("clipboard", %{"set" => "Grace"})
    assert Flow.replayable?("clipboard", %{"clear" => true})

    for cmd <- ~w(ui_scale text_scale appearance clipboard),
        do: refute(Flow.replayable?(cmd, %{}))
  end

  test "a display without environment control says so" do
    runtime = start_runtime!(ScaleApp)

    assert_raise ArgumentError, ~r/no UI scale, appearance or clipboard/, fn ->
      Inspector.appearance(runtime, :dark)
    end
  end
end
