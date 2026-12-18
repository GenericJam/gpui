# A small app with a planted bug for `mix gpui.monkey`'s tests: "Break" logs an error,
# as an app whose handler failed would. Run from the repository root with
#   mix run apps/gpui_dev/test/support/monkey_app.exs

defmodule MonkeyFixture.View do
  use GPUI.View

  require Logger

  @impl GPUI.View
  def render(assigns) do
    ~GPUI"""
    <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
      <div id="count" accessibility_role="button" phx-click="count" class="w-[120px] h-[32px] bg-slate-200">
        <text>Count {assigns.count}</text>
      </div>
      <div id="break" accessibility_role="button" phx-click="break" class="w-[120px] h-[32px] bg-red-200">
        <text>Break</text>
      </div>
      <text_input id="note" class="w-[220px] h-[28px]" value={assigns.note} placeholder="Note" phx-change="noted" />
    </div>
    """
  end

  @impl GPUI.View
  def handle_event("count", _event, assigns),
    do: {:noreply, %{assigns | count: assigns.count + 1}}

  def handle_event("noted", %{value: note}, assigns), do: {:noreply, %{assigns | note: note}}

  def handle_event("break", _event, assigns) do
    Logger.error("planted bug: Break was pressed")
    {:noreply, assigns}
  end
end

defmodule MonkeyFixture.App do
  use GPUI.Application

  @impl GPUI.Application
  def mount(_args) do
    {:ok,
     [
       window "Monkey Fixture" do
         size(360, 220)
         root(MonkeyFixture.View, count: 0, note: "")
       end
     ]}
  end
end

{:ok, _supervisor} = Supervisor.start_link([MonkeyFixture.App], strategy: :one_for_one)
IO.puts("Monkey fixture is running.")
# The supervisor is linked to this script's process: keep it alive.
Process.sleep(:infinity)
