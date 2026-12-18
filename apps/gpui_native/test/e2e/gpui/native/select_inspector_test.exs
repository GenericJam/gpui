defmodule GPUI.Native.SelectInspectorE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # A controlled select as an app uses one for a device: two choices, one it can't take
  # yet (disabled) and one that starts an action (setting a device up) and keeps the
  # current choice.
  defmodule ScanView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <div id="before" accessibility_role="button" phx-click="noop" class="w-[120px] h-[28px] bg-slate-200"><text>Before</text></div>
        <div class="w-[220px]">
          <UI.select
            id="scan-with"
            label="Scan with"
            value={assigns.scan_with}
            options={[
              %{label: "Phone", value: "phone"},
              %{label: "Scanner (none yet)", value: "scanner", disabled: true},
              %{label: "Webcam", value: "webcam"},
              %{label: "Set up a device…", value: "setup"}
            ]}
            phx-change="scan_with"
          />
        </div>
        <div id="after" accessibility_role="button" phx-click="noop" class="w-[120px] h-[28px] bg-slate-200"><text>After</text></div>
        <text id="setups">Setups: {assigns.setups}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("scan_with", %{value: "setup"}, assigns),
      do: {:noreply, %{assigns | setups: assigns.setups + 1}}

    def handle_event("scan_with", %{value: value}, assigns),
      do: {:noreply, %{assigns | scan_with: value}}

    def handle_event("noop", _event, assigns), do: {:noreply, assigns}
  end

  defmodule ScanApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Select E2E #{System.unique_integer([:positive])}" do
           size(420, 360)
           root(ScanView, scan_with: "phone", setups: 0)
         end
       ]}
    end
  end

  setup %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ScanApp)
    Inspector.settle(runtime)
    %{runtime: runtime}
  end

  test "choosing an action option succeeds on the delivered change; the select keeps its value",
       %{runtime: runtime} do
    result = Inspector.select_option(runtime, "scan-with", "Set up a device…")

    assert %{value: "phone", effect: %{verdict: verdict}} = result
    assert verdict =~ ~s(the application kept "phone")
    assert %{pass: true} = Inspector.expect(runtime, "setups", text: "Setups: 1")

    # The next choice starts from the value shown, not the refused one.
    assert %{value: "webcam"} = Inspector.select_option(runtime, "scan-with", "Webcam")
    assert Inspector.assigns(runtime).scan_with == "webcam"
  end

  test "a disabled option can't be chosen; the arrow keys pass over it", %{runtime: runtime} do
    assert_raise ArgumentError, ~r/"Scanner \(none yet\)" \(scanner\) is disabled/, fn ->
      Inspector.select_option(runtime, "scan-with", "scanner")
    end

    assert Inspector.assigns(runtime).scan_with == "phone"
    assert %{value: "webcam"} = Inspector.select_option(runtime, "scan-with", "webcam")
    assert %{value: "phone"} = Inspector.select_option(runtime, "scan-with", "Phone")
  end

  test "an open select's options are in the layout, inside it, and take clicks",
       %{runtime: runtime} do
    Inspector.click(runtime, "scan-with")

    options = Inspector.find(runtime, role: "option")

    assert [
             %{name: "Phone", selected: true},
             %{name: "Scanner (none yet)", enabled: false},
             %{name: "Webcam", enabled: true},
             %{name: "Set up a device…"}
           ] = options

    assert %{snapshot: snapshot} = Inspector.aria_snapshot(runtime, within: "scan-with")
    assert snapshot =~ ~s(option "Webcam")

    Inspector.click(runtime, role: "option", name: "Set up a device…")
    assert %{pass: true} = Inspector.expect(runtime, "setups", text: "Setups: 1")
    assert Inspector.assigns(runtime).scan_with == "phone"
    assert Inspector.find(runtime, role: "option") == []
  end

  test "Tab reaches the select and the layout says it is focused", %{runtime: runtime} do
    order = Inspector.tab_order(runtime)
    assert Enum.map(order.stops, & &1.id) == ~w(before scan-with after)
    assert order.problems == []

    Inspector.focus(runtime, "scan-with")
    assert [%{id: "scan-with", focused: true}] = Inspector.find(runtime, test_id: "scan-with")
  end
end
