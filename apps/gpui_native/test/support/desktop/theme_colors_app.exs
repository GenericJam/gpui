# The app GPUI.Native.ThemeColorsE2ETest drives (`HeadlessProcess.start!/3` with `app:`):
# components drawn in theme colours, with the app's own when GPUI_THEME_COLORS_E2E is set.

defmodule GPUI.TestSupport.ThemeColorsApp.View do
  use GPUI.View

  alias GPUI.UI

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div id="root" class="flex flex-col w-full h-full p-4 gap-4">
      <UI.data_table id="table" label="Papers" selected="two" total_count={2} item_height={40} header_height={40} class="w-[300px] h-[140px]">
        <UI.table_column id="name" label="Name" width={300} />
        <UI.table_row id="one"><text>One</text></UI.table_row>
        <UI.table_row id="two"><text>Two</text></UI.table_row>
      </UI.data_table>
      <UI.input id="field" label="Field" value="" phx-change="typed" class="w-[300px]" />
      <UI.progress id="progress" label="Progress" value={100} max={100} class="w-[300px]" />
      <UI.button id="ask" label="Ask" phx-click="ask" />
      <UI.Overlay.dialog id="question" open={assigns.asking} title="Sure?" position="center" width={200} phx-change="asking">
        <:content><text>Sure?</text></:content>
      </UI.Overlay.dialog>
    </div>
    """
  end

  @impl GPUI.View
  def handle_event("typed", _event, assigns), do: {:noreply, assigns}
  def handle_event("ask", _event, assigns), do: {:noreply, %{assigns | asking: true}}
  def handle_event("asking", %{value: open}, assigns), do: {:noreply, %{assigns | asking: open}}
end

defmodule GPUI.TestSupport.ThemeColorsApp do
  use GPUI.Application

  @impl GPUI.Application
  def mount(_args) do
    {:ok,
     [
       window System.fetch_env!("GPUI_HEADLESS_E2E_TITLE") do
         size(360, 400)
         root(GPUI.TestSupport.ThemeColorsApp.View, asking: false)
       end
     ]}
  end

  # Every accepted name, so that each is one the native library knows; those the test reads
  # differ by mode.
  def theme_colors do
    all = Map.new(GPUI.Display.Native.ThemeColors.names(), &{&1, 0x808080})

    %{
      light:
        Map.merge(all, %{
          table_selected: 0xCCFBF1,
          table_head: 0xFDE68A,
          table_row_border: 0xBE185D,
          input: 0x0F766E,
          progress_bar: 0x7C3AED,
          overlay: 0x0E131B,
          overlay_opacity: 0.5
        }),
      dark:
        Map.merge(all, %{
          table_selected: 0x134E4A,
          table_head: 0x78350F,
          table_row_border: 0xF9A8D4,
          input: 0x2DD4BF,
          progress_bar: 0xC4B5FD,
          overlay: 0xFF0000,
          overlay_opacity: 0.25
        })
    }
  end
end

own =
  if System.get_env("GPUI_THEME_COLORS_E2E"),
    do: [theme_colors: GPUI.TestSupport.ThemeColorsApp.theme_colors()],
    else: []

# The supervisor is linked to the process running this script, which must stay alive.
{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {GPUI.TestSupport.ThemeColorsApp,
       display_opts: [name: GPUI.TestSupport.ThemeColorsApp.Display, theme: :light] ++ own}
    ],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
