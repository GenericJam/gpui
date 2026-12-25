defmodule GPUI.Native.InspectorControlsE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  defmodule ControlsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-slate-900 text-white">
        <UI.tabs
          id="section-tabs"
          value={assigns.section}
          options={[
            %{label: "General", value: "general"},
            %{label: "Billing", value: "billing"},
            %{label: "Locked", value: "locked"}
          ]}
          phx-change="section_changed"
        />

        <div class="flex flex-row gap-3 items-center">
          <UI.button id="save-btn" label="Save" phx-click="saved" />
          <UI.checkbox id="agree-check" label="Agree" checked={assigns.agree} phx-change="agreed" />
          <UI.switch id="alerts-switch" label="Alerts" checked={assigns.alerts} phx-change="alerts_changed" />
        </div>

        <UI.input
          id="name-input"
          label="Display name"
          value={assigns.name}
          phx-change="named"
        />

        <div class="flex flex-row gap-3">
          <div class="w-[200px]">
            <UI.select
              id="role-select"
              label="Role"
              value={assigns.role}
              options={[{"Admin", "admin"}, {"Member", "member"}]}
              phx-change="role_changed"
            />
          </div>
          <div class="w-[200px]">
            <UI.combobox
              id="city-combo"
              label="City"
              value={assigns.city}
              options={[{"Austin", "austin"}, {"Berlin", "berlin"}]}
              phx-change="city_changed"
            />
          </div>
        </div>

        <UI.slider
          id="volume-slider"
          label="Volume"
          class="w-full h-6"
          value={assigns.volume}
          min={0}
          max={100}
          step={1}
          phx-change="volume_changed"
        />

        <UI.progress id="upload-progress" label="Upload" value={assigns.progress} max={100} />

        <div class="flex flex-row gap-6">
          <UI.radio_group
            id="plan-radio"
            label="Plan"
            value={assigns.plan}
            options={[
              %{label: "Free", value: "free"},
              %{label: "Pro", value: "pro", disabled: true},
              %{label: "Team", value: "team"}
            ]}
            phx-change="plan_changed"
          />

          <UI.radio_group
            id="density-radio"
            label="Density"
            orientation="horizontal"
            value={assigns.density}
            options={[
              %{label: "Compact", value: "compact"},
              %{label: "Cozy", value: "cozy"}
            ]}
            phx-change="density_changed"
          />
        </div>

        <text id="summary">
          Section: {assigns.section}; Plan: {assigns.plan}; Density: {assigns.density}; Saves: {assigns.saves}
        </text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("section_changed", %{value: "locked"}, assigns),
      do: {:noreply, %{assigns | refused: assigns.refused + 1}}

    def handle_event("section_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | section: value}}

    def handle_event("saved", _event, assigns),
      do: {:noreply, %{assigns | saves: assigns.saves + 1}}

    def handle_event("agreed", %{value: value}, assigns),
      do: {:noreply, %{assigns | agree: value}}

    def handle_event("alerts_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | alerts: value}}

    def handle_event("named", %{value: value}, assigns),
      do: {:noreply, %{assigns | name: value}}

    def handle_event("role_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | role: value}}

    def handle_event("city_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | city: value}}

    def handle_event("volume_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | volume: value}}

    def handle_event("plan_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | plan: value}}

    def handle_event("density_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | density: value}}
  end

  defmodule ControlsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Inspector Controls E2E #{System.unique_integer([:positive])}" do
           size(560, 620)

           root(ControlsView,
             section: "general",
             refused: 0,
             saves: 0,
             agree: false,
             alerts: false,
             name: "",
             role: "admin",
             city: "austin",
             volume: 40,
             progress: 65,
             plan: "free",
             density: "compact"
           )
         end
       ]}
    end
  end

  setup %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: ControlsApp)
    Inspector.settle(runtime)
    %{runtime: runtime}
  end

  test "finds all ten control kinds by id, role, and name", %{runtime: runtime} do
    controls = [
      {"save-btn", "button", "Save"},
      {"name-input", "textbox", "Display name"},
      {"agree-check", "checkbox", "Agree"},
      {"role-select", "combobox", "Role"},
      {"city-combo", "combobox", "City"},
      {"alerts-switch", "switch", "Alerts"},
      {"volume-slider", "slider", "Volume"},
      {"plan-radio", "radiogroup", "Plan"},
      {"upload-progress", "progressbar", "Upload"}
    ]

    for {id, role, name} <- controls do
      assert [%{id: ^id, role: ^role, name: ^name}] = Inspector.find(runtime, test_id: id)
      assert [%{id: ^id}] = Inspector.find(runtime, role: role, name: name, exact: true)
    end

    assert [%{id: "section-tabs", role: "tablist"}] =
             Inspector.find(runtime, test_id: "section-tabs")

    assert [%{id: "section-tabs"}] = Inspector.find(runtime, role: "tablist")

    # Sliders, radio groups, and tabs do not claim "focus"; progress has no features.
    for id <- ~w(volume-slider plan-radio section-tabs) do
      assert [element] = Inspector.find(runtime, test_id: id)
      refute "focus" in Map.get(element, :features, [])
    end

    assert [progress] = Inspector.find(runtime, test_id: "upload-progress")
    refute Map.has_key?(progress, :features)
  end

  test "chooses tabs and vertical/horizontal radio options by name; disabled options refuse",
       %{runtime: runtime} do
    # Tabs: click directly by role/name and via select_option.
    Inspector.click(runtime, role: "tab", name: "Billing")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:section], equals: "billing")

    assert %{value: "general"} = Inspector.select_option(runtime, "section-tabs", "General")
    assert Inspector.assigns(runtime).section == "general"

    assert_raise ArgumentError,
                 ~r/clicking "Locked" didn't select it; "General" \(general\) is selected instead/,
                 fn ->
                   Inspector.select_option(runtime, "section-tabs", "Locked", timeout: 400)
                 end

    assert Inspector.assigns(runtime).refused == 1

    # Vertical radio group: choose by name, disabled refuses, select_option works.
    Inspector.click(runtime, role: "radio", name: "Team")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:plan], equals: "team")

    assert_raise ArgumentError, ~r/disabled/, fn ->
      Inspector.select_option(runtime, "plan-radio", "Pro")
    end

    assert %{value: "free"} = Inspector.select_option(runtime, "plan-radio", "Free")
    assert Inspector.assigns(runtime).plan == "free"

    # Horizontal radio group: choose by name.
    Inspector.click(runtime, role: "radio", name: "Cozy")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:density], equals: "cozy")

    # Snapshot and tree list each tab and radio once under its control.
    %{snapshot: snap} = Inspector.aria_snapshot(runtime)
    assert snap =~ ~s(- tab "General" [selected])
    assert snap =~ ~s(- radio "Free" [checked])
    assert snap =~ ~s(- radio "Pro" [disabled])
    assert snap =~ ~s(- radio "Cozy" [checked])
    assert snap =~ ~s(- progressbar "Upload" #upload-progress: 65)
  end
end
