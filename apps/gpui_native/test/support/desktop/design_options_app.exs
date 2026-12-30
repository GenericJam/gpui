# The app GPUI.Native.DesignOptionsE2ETest drives (`HeadlessProcess.start!/3` with `app:`):
# the options and classes an app's own design sets, all of them with
# GPUI_DESIGN_OPTIONS_E2E and none without. Its font draws digits as boxes: a 1 is 0.2 em
# wide and the others 0.5 em, but with `tnum` the 1 is 0.5 em too. Its dark theme has no
# colours of its own, and the button named 5 takes the options off again (or puts them on).

defmodule GPUI.TestSupport.DesignOptionsApp.View do
  use GPUI.View

  alias GPUI.UI

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div id="root" class="flex w-full h-full p-4 gap-4 bg-white text-black">
      <div class="flex flex-col w-[300px] gap-4">
        {table(assigns)}
        {list(assigns)}
        <UI.drop_target id="drop" class="shrink-0" phx-drop="dropped">{scroll(assigns)}</UI.drop_target>
        <scroll id="beside" class="flex flex-col w-[300px] h-[100px] shrink-0"><div id="beside-content" class="w-full h-[300px] shrink-0"></div></scroll>
      </div>
      <div class={"flex flex-col w-[300px] gap-4 text-[20px] " <> assigns.numbers}>
        <text id="digits">1111</text>
        <div class="flex normal-nums"><text id="reset">1111</text></div>
        <div id="rich" class="h-[30px]"><UI.rich_text id="rich-text" label="Rich" text="1111" runs={[]} /></div>
        <UI.input id="field" label="Field" value="1111" phx-change="typed" class={"w-[200px] text-[20px] " <> assigns.shadow} />
        <text_input id="primitive" class="w-[200px] h-[32px]" value="1111" phx-change="typed" />
        <UI.button id="ask" label="0" phx-click="ask" />
        <div class="flex gap-2 pl-[160px]">
          <UI.button id="ask-tall" label="7" phx-click="ask_tall" />
          <UI.button id="toggle" label="5" phx-click="toggle" />
        </div>
        <div id="panel" class="group mt-[40px] w-[200px] h-[90px] bg-[#e0e0e0]">
          <scroll id="revealed" scrollbar="always" class="flex flex-col w-[200px] h-[90px] invisible group-hover:visible bg-white"><div class="w-full h-[60px] shrink-0"></div><UI.checkbox id="boxed" label="6" checked={false} phx-change="typed" /><div class="w-full h-[240px] shrink-0"></div></scroll>
        </div>
        <UI.Overlay.dialog id="question" open={assigns.asking} title="0" position="center" width={300} phx-change="asking" class={assigns.dialog}>
          <:content><div id="answer" class={"w-full " <> if(assigns.tall, do: "h-[1200px]", else: "h-[60px]")}></div></:content>
        </UI.Overlay.dialog>
      </div>
    </div>
    """
  end

  defp table(%{on: true} = assigns) do
    ~GPUI"""
    <UI.data_table id="table" label="Table" selected="row-2" total_count={20} item_height={30} header_height={30} sort_column="first" sort_direction={assigns.direction} cell_padding={8} sort_arrow="icon" scrollbar="always" phx-change="picked" phx-sort="sorted" class="w-[300px] h-[180px] shrink-0">
      {columns() ++ rows(assigns.on)}
    </UI.data_table>
    """
  end

  defp table(assigns) do
    ~GPUI"""
    <UI.data_table id="table" label="Table" selected="row-2" total_count={20} item_height={30} header_height={30} sort_column="first" sort_direction={assigns.direction} phx-change="picked" phx-sort="sorted" class="w-[300px] h-[180px] shrink-0">
      {columns() ++ rows(assigns.on)}
    </UI.data_table>
    """
  end

  # Wider than the table, which scrolls sideways.
  defp columns do
    [
      UI.table_column(%{
        id: "first",
        label: "000",
        width: 200,
        sortable: true,
        class: "text-[12px]"
      }),
      UI.table_column(%{id: "second", label: "000", width: 200})
    ]
  end

  defp rows(on) do
    for number <- 1..20 do
      class = if on and number == 4, do: "border-[#00ffff]", else: ""
      assigns = %{id: "row-#{number}", cell: "cell-#{number}", class: class}

      ~GPUI"""
      <UI.table_row id={assigns.id} class={assigns.class}><div id={assigns.cell} class="w-[20px] h-[10px]"></div><text>0</text></UI.table_row>
      """
    end
  end

  defp list(%{on: true} = assigns) do
    ~GPUI"""
    <UI.virtual_list id="list" label="List" total_count={20} item_height={30} scrollbar="always" phx-change="picked" class="w-[300px] h-[100px] shrink-0">{items(assigns)}</UI.virtual_list>
    """
  end

  defp list(assigns) do
    ~GPUI"""
    <UI.virtual_list id="list" label="List" total_count={20} item_height={30} phx-change="picked" class="w-[300px] h-[100px] shrink-0">{items(assigns)}</UI.virtual_list>
    """
  end

  defp items(_assigns) do
    for number <- 1..20 do
      assigns = %{id: "item-#{number}"}
      ~GPUI"<UI.virtual_list_item id={assigns.id}><text>0</text></UI.virtual_list_item>"
    end
  end

  defp scroll(%{on: true}) do
    ~GPUI"""
    <scroll id="over" scrollbar="always" class="flex flex-col w-[300px] h-[100px] shrink-0"><div id="over-content" class="w-full h-[300px] shrink-0 hover:bg-[#ffcc00]"></div></scroll>
    """
  end

  defp scroll(_assigns) do
    ~GPUI"""
    <scroll id="over" class="flex flex-col w-[300px] h-[100px] shrink-0"><div id="over-content" class="w-full h-[300px] shrink-0"></div></scroll>
    """
  end

  @impl GPUI.View
  def handle_event("ask", _event, assigns), do: {:noreply, %{assigns | asking: true}}
  def handle_event("asking", %{value: open}, assigns), do: {:noreply, %{assigns | asking: open}}

  def handle_event("dropped", _event, assigns),
    do: {:noreply, %{assigns | dropped: assigns.dropped + 1}}

  def handle_event("ask_tall", _event, assigns),
    do: {:noreply, %{assigns | asking: true, tall: true}}

  def handle_event("toggle", _event, assigns),
    do: {:noreply, Map.merge(assigns, GPUI.TestSupport.DesignOptionsApp.options(not assigns.on))}

  def handle_event("sorted", _event, assigns),
    do: {:noreply, %{assigns | direction: "descending"}}

  def handle_event(_event, _value, assigns), do: {:noreply, assigns}
end

defmodule GPUI.TestSupport.DesignOptionsApp do
  use GPUI.Application

  def on?, do: System.get_env("GPUI_DESIGN_OPTIONS_E2E") != nil

  def options(true) do
    %{
      on: true,
      numbers: "tabular-nums",
      shadow: "shadow-none",
      dialog: "pt-[22px] px-[24px] pb-[20px] rounded-[20px] shadow-none"
    }
  end

  def options(false), do: %{on: false, numbers: "", shadow: "", dialog: ""}

  @impl GPUI.Application
  def mount(_args) do
    assigns =
      Map.merge(options(on?()), %{asking: false, tall: false, dropped: 0, direction: "ascending"})

    {:ok,
     [
       window System.fetch_env!("GPUI_HEADLESS_E2E_TITLE") do
         size(660, 600)
         root(GPUI.TestSupport.DesignOptionsApp.View, Map.to_list(assigns))
       end
     ]}
  end
end

colors =
  if GPUI.TestSupport.DesignOptionsApp.on?(),
    do: [
      theme_colors: %{
        light: %{
          scrollbar_thumb: 0x00AA00,
          scrollbar_thumb_hover: 0x006600,
          table_head_border: 0xFF0000,
          table_row_border: 0xFF00FF,
          table_selected: 0x0000FF,
          table_selected_border: 0x0000C0
        }
      }
    ],
    else: []

digits = Path.expand("../fixtures/digits.ttf", __DIR__)

# The supervisor is linked to the process running this script, which must stay alive.
{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {GPUI.TestSupport.DesignOptionsApp,
       display_opts:
         [
           name: GPUI.TestSupport.DesignOptionsApp.Display,
           theme: :light,
           fonts: [digits],
           font_family: "GPUI Test Digits"
         ] ++ colors}
    ],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
