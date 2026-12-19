# The app GPUI.Native.HeadlessE2ETest drives. Headless mode is chosen once per OS process,
# when GPUI starts, so the test runs this in its own process (`mix run --no-halt`) with
# GPUI_HEADLESS=1, GPUI_INSPECT=1, the window title in GPUI_HEADLESS_E2E_TITLE and, in
# GPUI_HEADLESS_E2E_OPEN, the path its Help, Open and Show buttons hand to the system.

defmodule GPUI.TestSupport.HeadlessApp.View do
  use GPUI.View

  alias GPUI.Display.Native

  @display GPUI.TestSupport.HeadlessApp.Display

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div class="flex flex-col w-full h-full p-4 gap-3 bg-[#0f172a] text-white">
      <div class="flex gap-3">
        <text_input id="title" class="w-[200px] h-[32px]" value={assigns.title} placeholder="Title" phx-change="titled" />
        <div class="flex w-[170px]">
          <GPUI.UI.input id="note" label="Note" value={assigns.note} multiline={true} newlines={false} phx-change="noted" phx-submit="note_saved" phx-blur="note_left" />
        </div>
      </div>
      <text id="note-status">Saved: {assigns.saved}; Left: {assigns.left}</text>
      <div class="flex w-[170px]">
        <GPUI.UI.input id="memo" label="Memo" value={assigns.memo} multiline={true} newlines={false} phx-change="memo_changed" phx-submit="memo_saved" phx-blur="memo_left" />
      </div>
      <GPUI.UI.checkbox id="copy" label="Send copy" checked={assigns.copy} phx-change="copied" />
      <GPUI.UI.button id="count" label="Count" phx-click="count" />
      <div class="flex gap-3">
        <div id="card" drag_id="card" drag_label="Card" accessibility_role="group" accessibility_label="Card" class="w-[60px] h-[40px] bg-[#ff0000]"></div>
        <div id="bin" phx-item-drop="dropped" class="w-[120px] h-[40px] bg-[#334155]"><text>Bin</text></div>
      </div>
      <text id="status">Count: {assigns.count}; Dropped: {assigns.dropped}</text>
      <div class="flex gap-3">
        <GPUI.UI.button id="help" label="Help" phx-click="help" />
        <GPUI.UI.button id="open" label="Open" phx-click="open" />
        <GPUI.UI.button id="show" label="Show" phx-click="show" />
      </div>
    </div>
    """
  end

  @impl GPUI.View
  def handle_event("titled", %{value: title}, assigns), do: {:noreply, %{assigns | title: title}}
  def handle_event("copied", %{value: copy}, assigns), do: {:noreply, %{assigns | copy: copy}}
  def handle_event("noted", %{value: note}, assigns), do: {:noreply, %{assigns | note: note}}

  def handle_event("note_saved", %{value: note}, assigns),
    do: {:noreply, %{assigns | saved: note}}

  def handle_event("memo_changed", %{value: memo}, assigns),
    do: {:noreply, %{assigns | memo: memo}}

  # As CaraScan's name field does: Enter saves and lets go of the field.
  def handle_event("memo_saved", %{window_id: window_id}, assigns) do
    :ok = GPUI.Runtime.blur(GPUI.TestSupport.HeadlessApp.Runtime, window_id)
    {:noreply, assigns}
  end

  def handle_event("memo_left", _event, assigns), do: {:noreply, assigns}

  def handle_event("note_left", _event, assigns),
    do: {:noreply, %{assigns | left: assigns.left + 1}}

  def handle_event("count", _event, assigns),
    do: {:noreply, %{assigns | count: assigns.count + 1}}

  def handle_event("dropped", %{value: [drag_id, _target, _side]}, assigns),
    do: {:noreply, %{assigns | dropped: drag_id}}

  def handle_event("help", _event, assigns) do
    :ok = Native.open_url(@display, "file://" <> URI.encode(target()))
    {:noreply, assigns}
  end

  def handle_event("open", _event, assigns) do
    :ok = Native.open_path(@display, target())
    {:noreply, assigns}
  end

  def handle_event("show", _event, assigns) do
    :ok = Native.reveal_path(@display, target())
    {:noreply, assigns}
  end

  defp target, do: System.fetch_env!("GPUI_HEADLESS_E2E_OPEN")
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
           note: "",
           memo: "",
           saved: "",
           left: 0,
           copy: false,
           count: 0,
           dropped: "none"
         )
       end
     ]}
  end
end

# The supervisor is linked to the process running this script, which must stay alive.
{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {GPUI.TestSupport.HeadlessApp,
       name: GPUI.TestSupport.HeadlessApp.Runtime,
       display_opts: [name: GPUI.TestSupport.HeadlessApp.Display]}
    ],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
