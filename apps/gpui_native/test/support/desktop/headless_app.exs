# The app GPUI.Native.HeadlessE2ETest drives. Headless mode is chosen once per OS process,
# when GPUI starts, so the test runs this in its own process (`mix run --no-halt`) with
# GPUI_HEADLESS=1, GPUI_INSPECT=1 and the window title in GPUI_HEADLESS_E2E_TITLE.

defmodule GPUI.TestSupport.HeadlessApp.View do
  use GPUI.View

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div class="flex flex-col w-full h-full p-4 gap-3 bg-[#0f172a] text-white">
      <text_input id="title" class="w-[240px] h-[32px]" value={assigns.title} placeholder="Title" phx-change="titled" />
      <GPUI.UI.checkbox id="copy" label="Send copy" checked={assigns.copy} phx-change="copied" />
      <GPUI.UI.button id="count" label="Count" phx-click="count" />
      <div class="flex gap-3">
        <div id="card" drag_id="card" drag_label="Card" accessibility_role="group" accessibility_label="Card" class="w-[60px] h-[40px] bg-[#ff0000]"></div>
        <div id="bin" phx-item-drop="dropped" class="w-[120px] h-[40px] bg-[#334155]"><text>Bin</text></div>
      </div>
      <text id="status">Count: {assigns.count}; Dropped: {assigns.dropped}</text>
    </div>
    """
  end

  @impl GPUI.View
  def handle_event("titled", %{value: title}, assigns), do: {:noreply, %{assigns | title: title}}
  def handle_event("copied", %{value: copy}, assigns), do: {:noreply, %{assigns | copy: copy}}

  def handle_event("count", _event, assigns),
    do: {:noreply, %{assigns | count: assigns.count + 1}}

  def handle_event("dropped", %{value: [drag_id, _target, _side]}, assigns),
    do: {:noreply, %{assigns | dropped: drag_id}}
end

defmodule GPUI.TestSupport.HeadlessApp do
  use GPUI.Application

  @impl GPUI.Application
  def mount(_args) do
    {:ok,
     [
       window System.fetch_env!("GPUI_HEADLESS_E2E_TITLE") do
         size(420, 360)

         root(GPUI.TestSupport.HeadlessApp.View,
           title: "",
           copy: false,
           count: 0,
           dropped: "none"
         )
       end
     ]}
  end
end

# The supervisor is linked to the process running this script, which must stay alive.
{:ok, _supervisor} = Supervisor.start_link([GPUI.TestSupport.HeadlessApp], strategy: :one_for_one)
Process.sleep(:infinity)
