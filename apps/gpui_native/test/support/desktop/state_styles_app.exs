# The app GPUI.Native.StateStylesE2ETest drives (`HeadlessProcess.start!/3` with `app:`):
# state styles on containers, over a white window so each state's colour is easy to read.

defmodule GPUI.TestSupport.StateStylesApp.View do
  use GPUI.View

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div id="root" class="group/root flex flex-col w-full h-full p-4 gap-3 bg-white text-black">
      <div id="row" class="group/row flex items-center gap-2 w-[300px] h-[40px] px-2 bg-white hover:bg-[#dbeafe]">
        <text>Report.pdf</text>
        <button id="remove" class="invisible group-hover/row:visible" phx-click="removed">Remove</button>
      </div>
      <button id="press" class="w-[120px] h-[40px] bg-[#e5e7eb] active:bg-[#1e40af]" phx-click="pressed">Press</button>
      <div id="keyed" accessibility_role="list_item" class="w-[120px] h-[40px] bg-[#f3f4f6] focus-visible:bg-[#16a34a]" phx-click="keyed"><text>Keyed</text></div>
      <button id="ringed" class="w-[120px] h-[40px] bg-[#f3f4f6]" phx-click="ringed">Ringed</button>
      <div id="field" class="flex w-[300px] p-2 bg-[#f3f4f6] focus-within:bg-[#fef3c7]">
        <text_input id="name" class="w-[200px] h-[28px] bg-white" value={assigns.name} phx-change="named" />
      </div>
      <div id="plain-press" class="w-[120px] h-[24px] bg-[#e5e7eb] active:bg-[#1e40af]"></div>
      <div id="pressgroup" class="group flex gap-2 w-[300px] h-[30px] bg-[#f3f4f6]">
        <div id="follower" class="w-[40px] h-[20px] bg-[#e5e7eb] group-active:bg-[#1e40af]"></div>
        <div id="peek" class="invisible group-active:visible w-[40px] h-[20px] bg-[#16a34a]"></div>
      </div>
      <div id="contrast" class="w-[120px] h-[24px] bg-black text-white hover:bg-white"><text>Contrast</text></div>
      <GPUI.UI.select id="lang" label="Language" value={assigns.lang} options={[{"Rust", "rust"}, {"Elixir", "elixir"}, {"Zig", "zig"}]} phx-change="lang" />
      <text id="status">Clicked: {assigns.clicked}</text>
    </div>
    """
  end

  @impl GPUI.View
  def handle_event("named", %{value: name}, assigns), do: {:noreply, %{assigns | name: name}}
  def handle_event("lang", %{value: lang}, assigns), do: {:noreply, %{assigns | lang: lang}}
  def handle_event(event, _value, assigns), do: {:noreply, %{assigns | clicked: event}}
end

defmodule GPUI.TestSupport.StateStylesApp do
  use GPUI.Application

  @impl GPUI.Application
  def mount(_args) do
    {:ok,
     [
       window System.fetch_env!("GPUI_HEADLESS_E2E_TITLE") do
         size(360, 640)
         root(GPUI.TestSupport.StateStylesApp.View, name: "", lang: "rust", clicked: "nothing")
       end
     ]}
  end
end

# The supervisor is linked to the process running this script, which must stay alive.
{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {GPUI.TestSupport.StateStylesApp,
       display_opts: [name: GPUI.TestSupport.StateStylesApp.Display]}
    ],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
