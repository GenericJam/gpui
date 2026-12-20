# Example app for GPUI.Native.StubsE2ETest: exercises GPUI.Stub.call/4, GPUI.Stub.sink/2,
# {GPUI.Stub, fakes: [...]}, and GPUI_STUBS over the real inspector endpoint.

defmodule GPUI.TestSupport.StubsApp.FakeSensor do
  use GPUI.Stub,
    name: :sensor,
    doc: "Simulated sensor feed for stubs E2E test",
    scenarios: ["idle", "ready"]

  @impl GPUI.Stub
  def init("idle"), do: {:ok, %{mode: "idle", label: "Idle"}}
  def init("ready"), do: {:ok, %{mode: "ready", label: "Ready"}}
  def init(%{"label" => label}), do: {:ok, %{mode: "custom", label: label}}

  @impl GPUI.Stub
  def handle_call(:start, _args, state), do: {:reply, {:ok, state.label}, state}

  def handle_call(:ack, [reading], state),
    do: {:reply, {:ok, "acked:" <> reading}, state}

  @impl GPUI.Stub
  def handle_emit("reading", %{"value" => value}, state) do
    {:emit, [{:sensor_reading, value}], state}
  end
end

defmodule GPUI.TestSupport.StubsApp.Bridge do
  use GenServer
  require GPUI.Stub

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def ack(reading) do
    GPUI.Stub.call(:sensor, :ack, [reading], fn -> {:real_ack, reading} end)
  end

  @impl GenServer
  def init(opts) do
    GPUI.Stub.sink(:sensor, self())
    boot = GPUI.Stub.call(:sensor, :start, [], fn -> {:real, "unconfigured"} end)
    {:ok, %{runtime: Keyword.fetch!(opts, :runtime), boot: boot}}
  end

  @impl GenServer
  def handle_info({:sensor_reading, value}, state) do
    _ = GPUI.Runtime.send_view(state.runtime, 1, {:reading, value})
    {:noreply, state}
  end

  def handle_call(:boot, _from, state), do: {:reply, state.boot, state}
end

defmodule GPUI.TestSupport.StubsApp.View do
  use GPUI.View

  alias GPUI.TestSupport.StubsApp.Bridge

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div class="flex flex-col w-full h-full p-4 gap-3 bg-[#0f172a] text-white">
      <text id="boot">Boot: {assigns.boot}</text>
      <text id="reading">Reading: {assigns.reading}</text>
      <text id="ack-status">Ack: {assigns.ack}</text>
      <GPUI.UI.button id="ack-btn" label="Acknowledge" phx-click="ack" />
    </div>
    """
  end

  @impl GPUI.View
  def handle_event("ack", _event, assigns) do
    {:ok, ack} = Bridge.ack(assigns.reading)
    {:noreply, %{assigns | ack: ack}}
  end

  @impl GPUI.View
  def handle_info({:reading, value}, assigns) do
    {:noreply, %{assigns | reading: value}}
  end
end

defmodule GPUI.TestSupport.StubsApp do
  use GPUI.Application

  require GPUI.Stub

  @impl GPUI.Application
  def mount(_args) do
    boot =
      case GPUI.Stub.call(:sensor, :start, [], fn -> {:real, "real"} end) do
        {:ok, label} -> label
        {:real, label} -> label
      end

    {:ok,
     [
       window System.fetch_env!("GPUI_HEADLESS_E2E_TITLE") do
         size(380, 260)
         root(GPUI.TestSupport.StubsApp.View, boot: boot, reading: "none", ack: "none")
       end
     ]}
  end
end

{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {GPUI.Stub, fakes: [GPUI.TestSupport.StubsApp.FakeSensor]},
      {GPUI.TestSupport.StubsApp, name: GPUI.TestSupport.StubsApp.Runtime},
      {GPUI.TestSupport.StubsApp.Bridge, runtime: GPUI.TestSupport.StubsApp.Runtime}
    ],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
