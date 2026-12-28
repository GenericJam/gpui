# The app GPUI.Native.WindowStatesE2ETest and GPUI.Native.GesturesE2ETest drive, in their
# own process (required by the test) or headless in another (`window_states_app.exs`): it
# keeps the window states its view hears, taps on a button, the presses and releases of a
# pointer pad with when they came, and a list to scroll.

defmodule GPUI.TestSupport.WindowStatesApp.View do
  use GPUI.View

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div class="flex flex-col w-full h-full p-[10px] gap-[8px] bg-slate-900 text-white">
      <text id="states">States heard: {length(assigns.states)}</text>
      <div class="flex gap-[8px]">
        <button id="tap" class="flex items-center px-[8px] h-[30px] bg-slate-700" phx-click="tapped"><text>Tap</text></button>
        <text id="taps">Taps {assigns.taps}</text>
      </div>
      <div id="pad" class="flex items-center justify-center w-[200px] h-[50px] bg-slate-700" phx-pointer="pointer"><text>Hold</text></div>
      <scroll id="list" class="flex flex-col w-[240px] h-[120px] bg-slate-800" phx-scroll="scrolled">
        {Enum.map(0..19, &row/1)}
      </scroll>
    </div>
    """
  end

  defp row(n) do
    assigns = %{n: n}

    ~GPUI"""
    <div id={"row-#{assigns.n}"} class="w-full h-[30px] shrink-0 px-[8px]"><text>Row {assigns.n}</text></div>
    """
  end

  @impl GPUI.View
  def handle_window_event(:state, %{value: state}, assigns),
    do: {:noreply, %{assigns | states: assigns.states ++ [state]}}

  def handle_window_event(:close_request, _event, assigns), do: {:close, assigns}
  def handle_window_event(_event, _payload, assigns), do: {:noreply, assigns}

  @impl GPUI.View
  def handle_event("tapped", _event, assigns), do: {:noreply, %{assigns | taps: assigns.taps + 1}}

  # When each press and release reached the app, in its own milliseconds.
  def handle_event("pointer", %{value: %{phase: phase}}, assigns) when phase in [:down, :up],
    do:
      {:noreply,
       %{assigns | pointer: assigns.pointer ++ [[phase, System.monotonic_time(:millisecond)]]}}

  def handle_event(_event, _payload, assigns), do: {:noreply, assigns}
end

defmodule GPUI.TestSupport.WindowStatesApp do
  use GPUI.Application

  @impl GPUI.Application
  def mount(%{title: title}) do
    {:ok,
     [
       window title do
         size(420, 320)
         min_size(210, 160)
         root(GPUI.TestSupport.WindowStatesApp.View, states: [], taps: 0, pointer: [])
       end
     ]}
  end
end
