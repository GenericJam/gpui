defmodule GPUI.Native.ClickTargetInspectorE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector

  @moduletag :e2e
  @moduletag timeout: 120_000

  # A list row an app opens on click, with an action button of its own, and two sized
  # form controls: what the inspector says a click reaches is what the window does.
  defmodule RowsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <div id="row" class="flex items-center justify-between w-[320px] h-[48px] p-2 bg-slate-100"
          phx-click="row_opened">
          <text>Invoice 7</text>
          <div id="archive" accessibility_role="button" accessibility_label="Archive"
            class="w-[72px] h-[28px] bg-slate-300" phx-click="archived">
            <text>Archive</text>
          </div>
        </div>
        <UI.select id="plan" label="Plan" value="a" class="w-[200px]"
          options={[%{label: "A", value: "a"}, %{label: "B", value: "b"}]} phx-change="planned" />
        <UI.input id="name" label="Name" value="" class="w-[200px]" phx-change="named" />
        <text id="status">Opened: {assigns.opened}; archived: {assigns.archived}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("row_opened", _event, assigns),
      do: {:noreply, %{assigns | opened: assigns.opened + 1}}

    def handle_event("archived", _event, assigns),
      do: {:noreply, %{assigns | archived: assigns.archived + 1}}

    def handle_event(_event, _payload, assigns), do: {:noreply, assigns}
  end

  defmodule RowsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(420, 320)
           root(RowsView, opened: 0, archived: 0)
         end
       ]}
    end
  end

  setup do
    # Only the inspector drives it: no desktop driver.
    title = "GPUI Click Target E2E #{System.unique_integer([:positive])}"

    runtime =
      start_supervised!(
        {GPUI.Runtime, app: RowsApp, args: %{title: title}, display: GPUI.Display.Native}
      )

    Inspector.settle(runtime)
    %{runtime: runtime}
  end

  test "a click on a button in a clickable row reaches the button alone, as `at` says",
       %{runtime: runtime} do
    [archive] = Inspector.find(runtime, test_id: "archive")
    center = {archive.x + archive.width / 2, archive.y + archive.height / 2}
    assert Inspector.at(runtime, center).handlers["click"] == "archive"

    %{events: events} = Inspector.click(runtime, "archive")
    assert [%{event: "archived"}] = Enum.filter(events, &(&1.type == :click)), inspect(events)
    assert %{pass: true} = Inspector.expect(runtime, "status", text: "Opened: 0; archived: 1")

    # Beside the button, the row takes the click.
    [row] = Inspector.find(runtime, test_id: "row")
    beside = {row.x + row.width / 2, row.y + row.height / 2}
    assert Inspector.at(runtime, beside).handlers["click"] == "row"
    Inspector.click(runtime, "row")
    assert %{pass: true} = Inspector.expect(runtime, "status", text: "Opened: 1; archived: 1")
  end

  test "a sized select and input are laid out at their width", %{runtime: runtime} do
    for id <- ["plan", "name"] do
      assert [%{width: width}] = Inspector.find(runtime, test_id: id)
      assert_in_delta width, 200, 0.5, id
    end
  end
end
