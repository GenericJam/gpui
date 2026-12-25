defmodule GPUI.Inspector.ControlsTest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{A11y, Flow, Model, OSA11y, Recorder, Recording, Server}

  defmodule ControlsDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          layout_fn: Keyword.fetch!(opts, :layout),
          on_input: Keyword.get(opts, :on_input),
          inputs: [],
          frame: 1,
          token: 1,
          snapshot: nil,
          events: [],
          extra: Keyword.get(opts, :initial, %{})
        }
      end)
    end

    def inputs(display), do: Agent.get(display, &Enum.reverse(&1.inputs))
    def clear_inputs(display), do: Agent.update(display, &%{&1 | inputs: []})
    def extra(display), do: Agent.get(display, & &1.extra)

    def element(index, tag, {x, y, w, h}, opts \\ []) do
      %{
        id: Keyword.get(opts, :id),
        index: index,
        tag: tag,
        order: Keyword.get(opts, :order, index),
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        features: Keyword.get(opts, :features, []),
        role: Keyword.get(opts, :role),
        label: Keyword.get(opts, :label),
        text: Keyword.get(opts, :text),
        focused: Keyword.get(opts, :focused, false),
        value: Keyword.get(opts, :value),
        owner: Keyword.get(opts, :owner)
      }
    end

    @impl GPUI.Display
    def sync(display, snapshot) do
      Agent.update(display, fn state ->
        %{state | snapshot: snapshot, frame: state.frame + 1, token: state.token + 1}
      end)
    end

    @impl GPUI.Display
    def drain_events(display) do
      Agent.get_and_update(display, fn state ->
        {{:ok, Enum.reverse(state.events)}, %{state | events: []}}
      end)
    end

    @impl GPUI.Display
    def inject_event(display, event) do
      Agent.update(display, fn state -> %{state | events: [event | state.events]} end)
    end

    @impl GPUI.Display
    def presentation_capabilities(_display) do
      %{
        headless: true,
        supports_native_windows: false,
        supports_focus_management: true
      }
    end

    @impl GPUI.Display
    def frame_token(display, _window_id), do: {:ok, Agent.get(display, & &1.token)}

    @impl GPUI.Display
    def await_frame(_display, _window_id, _timeout), do: :ok

    @impl GPUI.Display
    def inspect_layout(display, window_id) do
      Agent.get(display, fn state ->
        elements = state.layout_fn.(state)

        {:ok,
         %{
           window_id: window_id,
           frame: state.frame,
           newly_enabled: false,
           width: 600.0,
           height: 500.0,
           elements: elements
         }}
      end)
    end

    @impl GPUI.Display
    def inject_input(display, window_id, input) do
      Agent.get_and_update(display, fn state ->
        recorded = Map.put(input, :window_id, window_id)
        state = %{state | inputs: [recorded | state.inputs], frame: state.frame + 1}

        case state.on_input do
          nil ->
            {:ok, state}

          fun ->
            case fun.(input, window_id, state) do
              {:ok, events, new_state} ->
                {:ok, %{new_state | events: Enum.reverse(events) ++ new_state.events}}

              {:error, reason, new_state} ->
                {{:error, reason}, new_state}
            end
        end
      end)
    end
  end

  defmodule ControlsView do
    use GPUI.View

    defp el(type, attrs, children \\ []),
      do: %GPUI.Element{type: type, attrs: Map.to_list(attrs), children: children}

    @impl GPUI.View
    def render(assigns) do
      el(:div, %{id: "root"}, [
        el(:ui_tabs, %{
          id: "section",
          value: assigns.section,
          options: [
            %{label: "General", value: "general"},
            %{label: "Billing", value: "billing"},
            %{label: "Refused", value: "refused"}
          ],
          "phx-change": "section_changed"
        }),
        el(:ui_radio_group, %{
          id: "plan",
          label: "Plan",
          value: assigns.plan,
          options: [
            %{label: "Free", value: "free"},
            %{label: "Pro", value: "pro", disabled: true},
            %{label: "Team", value: "team"},
            %{label: "Locked", value: "locked"}
          ],
          "phx-change": "plan_changed"
        }),
        el(:ui_tabs, %{
          id: "other-tabs",
          value: assigns.other_section,
          options: [
            %{label: "General", value: "general"},
            %{label: "Advanced", value: "advanced"}
          ],
          "phx-change": "other_changed"
        }),
        el(:ui_slider, %{
          id: "volume",
          label: "Volume",
          value: assigns.volume,
          min: 0,
          max: 100,
          "phx-change": "volume_changed"
        }),
        el(:ui_progress, %{
          id: "upload",
          label: "Upload",
          value: 60,
          max: 100,
          indeterminate: false
        }),
        el(:ui_progress, %{
          id: "loading",
          label: "Loading",
          value: 0,
          max: 100,
          indeterminate: true
        }),
        el(:ui_button, %{id: "save-btn", label: "Save", "phx-click": "saved"}),
        el(:div, %{id: "drag-from", drag_id: "card-1"}),
        el(:div, %{id: "drag-to"})
      ])
    end

    @impl GPUI.View
    def handle_event("section_changed", %{value: "refused"}, assigns),
      do: {:noreply, assigns}

    def handle_event("section_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | section: value}}

    def handle_event("plan_changed", %{value: "locked"}, assigns),
      do: {:noreply, assigns}

    def handle_event("plan_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | plan: value}}

    def handle_event("other_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | other_section: value}}

    def handle_event("volume_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | volume: value}}

    def handle_event("saved", _event, assigns),
      do: {:noreply, %{assigns | saves: assigns.saves + 1}}
  end

  defmodule ControlsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      assigns =
        Keyword.merge(
          [
            section: "general",
            plan: "free",
            other_section: "general",
            volume: 50,
            saves: 0
          ],
          args
        )

      {:ok,
       [
         window "Controls Test" do
           size(600, 500)
           root(ControlsView, assigns)
         end
       ]}
    end
  end

  # Tree indices in ControlsView (viewport = 0, div#root = 1):
  # 2: ui_tabs#section
  # 3: ui_radio_group#plan
  # 4: ui_tabs#other-tabs
  # 5: ui_slider#volume
  # 6: ui_progress#upload
  # 7: ui_progress#loading
  # 8: ui_button#save-btn
  # 9: div#drag-from
  # 10: div#drag-to
  #
  # Owned parts intentionally carry LOWER `order` than their parent controls
  # (matching GPUI's `on_children_prepainted` post-order recording of component_meta).
  defp controls_layout(_state) do
    [
      ControlsDisplay.element(1, "div", {0, 0, 600, 500}, id: "root", order: 0),
      # Tabs #section options prepaint before ui_tabs#section's component_meta
      ControlsDisplay.element(0, "ui_tab", {10, 10, 90, 32},
        owner: 2,
        role: "tab",
        label: "General",
        value: "general",
        features: ["click"],
        order: 1
      ),
      ControlsDisplay.element(1, "ui_tab", {104, 10, 96, 32},
        owner: 2,
        role: "tab",
        label: "Billing",
        value: "billing",
        features: ["click"],
        order: 2
      ),
      ControlsDisplay.element(2, "ui_tab", {204, 10, 90, 32},
        owner: 2,
        role: "tab",
        label: "Refused",
        value: "refused",
        features: ["click"],
        order: 3
      ),
      ControlsDisplay.element(2, "ui_tabs", {10, 10, 300, 32},
        id: "section",
        features: ["click"],
        order: 4
      ),
      # Radio group #plan options prepaint before ui_radio_group#plan's component_meta
      ControlsDisplay.element(0, "ui_radio_option", {10, 60, 120, 24},
        owner: 3,
        role: "radio",
        label: "Free",
        value: "free",
        features: ["click"],
        order: 5
      ),
      ControlsDisplay.element(1, "ui_radio_option", {10, 92, 120, 24},
        owner: 3,
        role: "radio",
        label: "Pro",
        value: "pro",
        features: [],
        order: 6
      ),
      ControlsDisplay.element(2, "ui_radio_option", {10, 124, 120, 24},
        owner: 3,
        role: "radio",
        label: "Team",
        value: "team",
        features: ["click"],
        order: 7
      ),
      ControlsDisplay.element(3, "ui_radio_option", {10, 156, 120, 24},
        owner: 3,
        role: "radio",
        label: "Locked",
        value: "locked",
        features: ["click"],
        order: 8
      ),
      ControlsDisplay.element(3, "ui_radio_group", {10, 60, 200, 140},
        id: "plan",
        label: "Plan",
        features: ["click"],
        order: 9
      ),
      # Second tab bar sharing "General"
      ControlsDisplay.element(0, "ui_tab", {10, 220, 100, 32},
        owner: 4,
        role: "tab",
        label: "General",
        value: "general",
        features: ["click"],
        order: 10
      ),
      ControlsDisplay.element(1, "ui_tab", {114, 220, 100, 32},
        owner: 4,
        role: "tab",
        label: "Advanced",
        value: "advanced",
        features: ["click"],
        order: 11
      ),
      ControlsDisplay.element(4, "ui_tabs", {10, 220, 240, 32},
        id: "other-tabs",
        features: ["click"],
        order: 12
      ),
      ControlsDisplay.element(5, "ui_slider", {10, 270, 240, 24},
        id: "volume",
        label: "Volume",
        features: ["click"],
        order: 13
      ),
      ControlsDisplay.element(6, "ui_progress", {10, 310, 240, 24},
        id: "upload",
        label: "Upload",
        features: [],
        order: 14
      ),
      ControlsDisplay.element(7, "ui_progress", {10, 350, 240, 24},
        id: "loading",
        label: "Loading",
        features: [],
        order: 15
      ),
      ControlsDisplay.element(8, "ui_button", {10, 390, 100, 30},
        id: "save-btn",
        label: "Save",
        features: ["click", "focus"],
        order: 16
      ),
      ControlsDisplay.element(9, "div", {130, 390, 80, 30},
        id: "drag-from",
        features: ["drag_source"],
        order: 17
      ),
      ControlsDisplay.element(10, "div", {240, 390, 80, 30},
        id: "drag-to",
        features: ["drop_target"],
        order: 18
      )
    ]
  end

  defp controls_on_input(%{kind: "up", x: x, y: y}, window_id, state) do
    events =
      cond do
        in_rect?(x, y, {10, 10, 90, 32}) ->
          [%{window_id: window_id, type: :change, event: "section_changed", value: "general"}]

        in_rect?(x, y, {104, 10, 96, 32}) ->
          [%{window_id: window_id, type: :change, event: "section_changed", value: "billing"}]

        in_rect?(x, y, {204, 10, 90, 32}) ->
          [%{window_id: window_id, type: :change, event: "section_changed", value: "refused"}]

        in_rect?(x, y, {10, 60, 120, 24}) ->
          [%{window_id: window_id, type: :change, event: "plan_changed", value: "free"}]

        in_rect?(x, y, {10, 124, 120, 24}) ->
          [%{window_id: window_id, type: :change, event: "plan_changed", value: "team"}]

        in_rect?(x, y, {10, 156, 120, 24}) ->
          [%{window_id: window_id, type: :change, event: "plan_changed", value: "locked"}]

        in_rect?(x, y, {114, 220, 100, 32}) ->
          [%{window_id: window_id, type: :change, event: "other_changed", value: "advanced"}]

        in_rect?(x, y, {10, 390, 100, 30}) ->
          [%{window_id: window_id, type: :click, event: "saved"}]

        true ->
          []
      end

    {:ok, events, state}
  end

  defp controls_on_input(_input, _window_id, state), do: {:ok, [], state}

  defp in_rect?(x, y, {rx, ry, rw, rh}),
    do: x >= rx and x <= rx + rw and y >= ry and y <= ry + rh

  defp start_controls(opts \\ []) do
    display_opts =
      Keyword.merge(
        [layout: &controls_layout/1, on_input: &controls_on_input/3],
        opts
      )

    runtime =
      start_supervised!(
        {GPUI.Runtime, app: ControlsApp, display: ControlsDisplay, display_opts: display_opts}
      )

    display = :sys.get_state(runtime).display
    {runtime, display}
  end

  describe "sliders, progress bars, tabs, and radio groups" do
    test "finds controls by role, id, and name; tabs and radios are distinct elements" do
      {runtime, _display} = start_controls()

      assert [%{id: "volume", role: "slider", name: "Volume", features: ["click"]}] =
               Inspector.find(runtime, role: "slider", name: "Volume")

      assert [%{id: "upload", role: "progressbar", name: "Upload", value: 60}] =
               Inspector.find(runtime, role: "progressbar", name: "Upload")

      assert [%{id: "loading", role: "progressbar", name: "Loading"} = loading] =
               Inspector.find(runtime, role: "progressbar", name: "Loading")

      refute Map.has_key?(loading, :value)
      refute Map.has_key?(loading, :features)

      assert [%{id: "plan", role: "radiogroup", name: "Plan", features: ["click"]}] =
               Inspector.find(runtime, role: "radiogroup", name: "Plan")

      assert [
               %{role: "tab", name: "Billing", tag: "ui_tab", owner: 2, enabled: true}
             ] = Inspector.find(runtime, role: "tab", name: "Billing")

      assert [
               %{role: "radio", name: "Pro", tag: "ui_radio_option", owner: 3, enabled: false}
             ] = Inspector.find(runtime, role: "radio", name: "Pro")

      # Two tab bars both have a "General" tab; within: disambiguates.
      assert length(Inspector.find(runtime, role: "tab", name: "General")) == 2

      assert_raise ArgumentError, ~r/matches 2 elements/, fn ->
        Inspector.click(runtime, [role: "tab", name: "General"], timeout: 100)
      end

      assert [%{role: "tab", name: "General", owner: 4}] =
               Inspector.find(runtime, role: "tab", name: "General", within: "other-tabs")
    end

    test "click and select_option choose tabs and radio options and report refused selections" do
      {runtime, _display} = start_controls()

      # Direct click by role and name on a tab and radio option.
      Inspector.click(runtime, role: "tab", name: "Billing")
      assert Inspector.assigns(runtime).section == "billing"

      Inspector.click(runtime, role: "radio", name: "Team")
      assert Inspector.assigns(runtime).plan == "team"

      # Disabled radio option refuses click and select_option.
      assert_raise ArgumentError, ~r/disabled/, fn ->
        Inspector.click(runtime, [role: "radio", name: "Pro"], timeout: 100)
      end

      assert_raise ArgumentError, ~r/disabled/, fn ->
        Inspector.select_option(runtime, "plan", "Pro")
      end

      # select_option by label and value; already selected is a no-op.
      assert %{value: "general"} = Inspector.select_option(runtime, "section", "General")
      assert Inspector.assigns(runtime).section == "general"

      assert %{effect: %{verdict: "no action: already selected"}} =
               Inspector.select_option(runtime, "section", "general")

      assert %{value: "free"} = Inspector.select_option(runtime, "plan", "free")
      assert Inspector.assigns(runtime).plan == "free"

      # click with option: delegates to select_option for tabs and radio groups too.
      assert %{value: "advanced"} =
               Inspector.click(runtime, "other-tabs", option: "Advanced")

      assert Inspector.assigns(runtime).other_section == "advanced"

      # Refused selection names what is selected instead.
      assert_raise ArgumentError,
                   ~r/clicking "Refused" didn't select it; "General" \(general\) is selected instead/,
                   fn ->
                     Inspector.select_option(runtime, "section", "Refused", timeout: 150)
                   end

      assert_raise ArgumentError,
                   ~r/clicking "Locked" didn't select it; "Free" \(free\) is selected instead/,
                   fn ->
                     Inspector.select_option(runtime, "plan", "Locked", timeout: 150)
                   end

      # Non-selectable control names all four selectable control kinds.
      assert_raise ArgumentError,
                   ~r/ui_select, ui_combobox, ui_tabs, ui_radio_group/,
                   fn ->
                     Inspector.select_option(runtime, "save-btn", "anything")
                   end
    end

    test "aria_snapshot and tree list each tab and radio once under its control, with no loose text" do
      {runtime, _display} = start_controls()

      %{snapshot: snap} = Inspector.aria_snapshot(runtime)
      assert snap =~ ~s(- tablist #section:\n)
      assert snap =~ ~s(  - tab "General" [selected]\n)
      assert snap =~ ~s(  - tab "Billing"\n)
      assert snap =~ ~s(- radiogroup "Plan" #plan:\n)
      assert snap =~ ~s(  - radio "Free" [checked]\n)
      assert snap =~ ~s(  - radio "Pro" [disabled]\n)
      assert snap =~ ~s(  - radio "Team"\n)
      assert snap =~ ~s(- slider "Volume" #volume: 50\n)
      assert snap =~ ~s(- progressbar "Upload" #upload: 60\n)
      assert snap =~ ~s(- progressbar "Loading" #loading\n)
      refute snap =~ ~s(- text: Billing)
      refute snap =~ ~s(- text: Team)

      %{nodes: nodes} = Inspector.aria_snapshot(runtime, within: "section", format: :tree)
      assert [%{role: "tablist", id: "section", children: tabs} = tablist] = nodes
      refute Map.has_key?(tablist, :options)

      assert Enum.map(tabs, &{&1.role, &1.name, &1[:selected]}) == [
               {"tab", "General", true},
               {"tab", "Billing", nil},
               {"tab", "Refused", nil}
             ]

      %{nodes: radio_nodes} = Inspector.aria_snapshot(runtime, within: "plan", format: :tree)
      assert [%{role: "radiogroup", id: "plan", children: radios} = group] = radio_nodes
      refute Map.has_key?(group, :options)

      assert Enum.map(radios, &{&1.role, &1.name, &1[:checked], &1[:enabled]}) == [
               {"radio", "Free", true, nil},
               {"radio", "Pro", false, false},
               {"radio", "Team", false, nil},
               {"radio", "Locked", false, nil}
             ]

      tree = Inspector.tree(runtime)
      section = Enum.find(tree.children, &(&1[:id] == "section"))
      plan = Enum.find(tree.children, &(&1[:id] == "plan"))

      assert Enum.map(section.children, &{&1.tag, &1.label, &1[:selected]}) == [
               {:ui_tab, "General", true},
               {:ui_tab, "Billing", nil},
               {:ui_tab, "Refused", nil}
             ]

      assert Enum.map(plan.children, &{&1.tag, &1.label, &1[:checked], &1[:enabled]}) == [
               {:ui_radio_option, "Free", true, true},
               {:ui_radio_option, "Pro", false, false},
               {:ui_radio_option, "Team", false, true},
               {:ui_radio_option, "Locked", false, true}
             ]
    end

    test "hit-testing puts tabs and radio options above their parent even when parent order is higher" do
      {runtime, _display} = start_controls()

      # Billing tab center: {152, 26}; ui_tab has order 2 while ui_tabs has order 4.
      hit = Inspector.at(runtime, {152, 26})
      assert [%{tag: "ui_tab", label: "Billing"} | _] = hit.stack
      assert hit.handlers["click"] =~ "ui_tab #"

      # Team radio center: {70, 136}; ui_radio_option has order 7 while ui_radio_group has order 9.
      radio_hit = Inspector.at(runtime, {70, 136})
      assert [%{tag: "ui_radio_option", label: "Team"} | _] = radio_hit.stack
      assert radio_hit.handlers["click"] =~ "ui_radio_option #"
    end
  end

  describe "ordinary drag failure cleanup" do
    test "releases the button outside when a move fails partway and the next click runs plain" do
      on_input = fn input, window_id, state ->
        case input do
          %{kind: "down"} ->
            {:ok, [], %{state | extra: Map.put(state.extra, :button_held, true)}}

          %{kind: "move", button: "left"} ->
            if state.extra[:fail_drag_move] do
              {:error, :simulated_move_failure,
               %{state | extra: Map.put(state.extra, :fail_drag_move, false)}}
            else
              {:ok, [], state}
            end

          %{kind: "up"} ->
            {:ok, events, new_state} = controls_on_input(input, window_id, state)
            {:ok, events, %{new_state | extra: Map.put(new_state.extra, :button_held, false)}}

          _other ->
            controls_on_input(input, window_id, state)
        end
      end

      {runtime, display} =
        start_controls(
          on_input: on_input,
          initial: %{fail_drag_move: true, button_held: false}
        )

      assert_raise ArgumentError, ~r/simulated_move_failure/, fn ->
        Inspector.drag(runtime, "drag-from", "drag-to", steps: 2)
      end

      inputs = ControlsDisplay.inputs(display)

      assert Enum.take(inputs, -2) == [
               %{window_id: 1, kind: "move", x: -1, y: -1, button: "left"},
               %{window_id: 1, kind: "up", x: -1, y: -1, button: "left"}
             ]

      refute ControlsDisplay.extra(display).button_held

      # Next plain click works cleanly with no stuck button.
      ControlsDisplay.clear_inputs(display)
      Inspector.click(runtime, "save-btn")
      assert Inspector.assigns(runtime).saves == 1

      assert Enum.map(ControlsDisplay.inputs(display), &{&1.kind, &1[:modifiers]}) == [
               {"move", nil},
               {"down", []},
               {"up", []}
             ]
    end
  end

  describe "modifier aliases and validation" do
    test "pointer and keyboard actions accept all aliases and reject unknown modifiers" do
      {runtime, display} = start_controls()

      aliases =
        ~w(shift alt option ctrl control cmd command super win platform primary secondary fn)

      assert Server.specs()
             |> Enum.find(&(&1.name == "click"))
             |> get_in([:args, "properties", "modifiers", "items", "enum"]) == aliases

      Inspector.click(runtime, "save-btn", modifiers: [:Shift, "option", "control", "win", "fn"])
      down = Enum.find(ControlsDisplay.inputs(display), &(&1.kind == "down"))
      assert down.modifiers == ~w(shift option control win fn)

      ControlsDisplay.clear_inputs(display)
      Inspector.hover(runtime, "save-btn", modifiers: ["command", "secondary"])

      assert [%{kind: "move", modifiers: ["command", "secondary"]}] =
               ControlsDisplay.inputs(display)

      ControlsDisplay.clear_inputs(display)
      Inspector.scroll(runtime, "root", {0, 20}, modifiers: ["primary", "super"])
      scroll = Enum.find(ControlsDisplay.inputs(display), &(&1.kind == "scroll"))
      assert scroll.modifiers == ["primary", "super"]

      ControlsDisplay.clear_inputs(display)
      Inspector.press(runtime, "s", modifiers: ["option", "control", "primary"])
      assert [%{kind: "key", key: "alt-ctrl-secondary-s"}] = ControlsDisplay.inputs(display)

      for action <- [
            fn -> Inspector.click(runtime, "save-btn", modifiers: ["meta"]) end,
            fn -> Inspector.hover(runtime, "save-btn", modifiers: ["meta"]) end,
            fn -> Inspector.move(runtime, "save-btn", modifiers: ["meta"]) end,
            fn -> Inspector.down(runtime, "save-btn", modifiers: ["meta"]) end,
            fn -> Inspector.up(runtime, "save-btn", modifiers: ["meta"]) end,
            fn -> Inspector.scroll(runtime, "root", {0, 10}, modifiers: ["meta"]) end,
            fn -> Inspector.pinch(runtime, "root", 1.5, modifiers: ["meta"]) end,
            fn -> Inspector.press(runtime, "s", modifiers: ["meta"]) end
          ] do
        err = assert_raise ArgumentError, action
        assert err.message =~ ~s(unknown modifier "meta")
      end
    end

    test "select_option works on tabs and radio groups over the wire" do
      {runtime, _display} = start_controls()

      {:ok, flow} =
        Flow.parse(
          %{
            "name" => "wire select_option",
            "steps" => [
              %{
                "cmd" => "select_option",
                "args" => %{"target" => "section", "option" => "Billing"}
              },
              %{"cmd" => "select_option", "args" => %{"target" => "plan", "option" => "Team"}}
            ]
          },
          "wire.json"
        )

      assert %{passed: true, executed: 2} = Flow.run(runtime, flow)
      assert Inspector.assigns(runtime).section == "billing"
      assert Inspector.assigns(runtime).plan == "team"
    end
  end

  describe "recording and replaying tab and radio clicks" do
    test "records a click on a tab and a radio option and replays both against the runtime" do
      {runtime, _display} = start_controls()
      %{windows: [%{id: window_id, root: %{tree: tree}}]} = GPUI.Runtime.snapshot!(runtime)
      {:ok, layout} = ControlsDisplay.inspect_layout(:sys.get_state(runtime).display, window_id)
      model = Model.build(layout, tree)

      # Click center of "Billing" tab ({152, 26}) and "Team" radio ({70, 136}).
      raw_inputs = [
        %{
          kind: "down",
          window_id: window_id,
          x: 152.0,
          y: 26.0,
          button: "left",
          clicks: 1,
          modifiers: []
        },
        %{
          kind: "up",
          window_id: window_id,
          x: 152.0,
          y: 26.0,
          button: "left",
          clicks: 1,
          modifiers: []
        },
        %{
          kind: "down",
          window_id: window_id,
          x: 70.0,
          y: 136.0,
          button: "left",
          clicks: 1,
          modifiers: []
        },
        %{
          kind: "up",
          window_id: window_id,
          x: 70.0,
          y: 136.0,
          button: "left",
          clicks: 1,
          modifiers: []
        }
      ]

      steps =
        raw_inputs
        |> Enum.map(&Recorder.resolve(model, &1, window_id))
        |> Enum.reduce(Recording.new(primary: "cmd"), &Recording.add(&2, &1))
        |> Recording.steps()

      assert steps == [
               %{
                 "cmd" => "click",
                 "args" => %{"target" => %{"role" => "tab", "name" => "Billing", "exact" => true}}
               },
               %{
                 "cmd" => "click",
                 "args" => %{"target" => %{"role" => "radio", "name" => "Team", "exact" => true}}
               }
             ]

      # Replay the recorded flow against the live runtime.
      {:ok, flow} =
        Flow.parse(
          %{"name" => "recorded tab and radio", "steps" => steps},
          "recorded.json"
        )

      assert %{passed: true, executed: 2} = Flow.run(runtime, flow)
      assert Inspector.assigns(runtime).section == "billing"
      assert Inspector.assigns(runtime).plan == "team"

      # Codegen produces valid ExUnit calls for the recorded steps.
      source = Flow.Codegen.to_exunit(flow, app: ControlsApp)
      assert source =~ ~s[Inspector.click(runtime, %{role: "tab", name: "Billing", exact: true})]
      assert source =~ ~s[Inspector.click(runtime, %{role: "radio", name: "Team", exact: true})]
    end
  end

  describe "a11y audits and OS accessibility compatibility" do
    test "a11y audit reports no false findings for tabs, radio groups, sliders, and progress bars" do
      {runtime, _display} = start_controls()
      %{windows: [%{id: window_id, root: %{tree: tree}}]} = GPUI.Runtime.snapshot!(runtime)
      {:ok, layout} = ControlsDisplay.inspect_layout(:sys.get_state(runtime).display, window_id)
      model = Model.build(layout, tree)

      report = A11y.audit(model, ~w(name label alt role state duplicate_id))
      assert report.findings == []
    end

    test "OS accessibility readers match inspector progressbar against platform progress" do
      for reader <- [OSA11y.AX, OSA11y.ATSPI, OSA11y.UIA] do
        assert reader.equivalent_roles()["progressbar"] == ["progress"]
      end

      inspector_nodes = [
        %{role: "progressbar", name: "Upload", id: "upload", value: 60},
        %{role: "progressbar", name: "Loading", id: "loading"},
        %{
          role: "radiogroup",
          name: "Plan",
          id: "plan",
          children: [
            %{role: "radio", name: "Free", checked: true},
            %{role: "radio", name: "Team", checked: false}
          ]
        }
      ]

      os_tree = %OSA11y.Tree{
        platform: "macos",
        api: "ax",
        api_name: "NSAccessibility",
        name: "Controls Test",
        focus: true,
        equivalent_roles: OSA11y.AX.equivalent_roles(),
        nodes: [
          %{role: "progress", name: "Upload", id: "upload", value: 60.0},
          %{role: "progress", name: "Loading", id: "loading"},
          %{
            role: "radiogroup",
            name: "Plan",
            id: "plan",
            children: [
              %{role: "radio", name: "Free", checked: true},
              %{role: "radio", name: "Team", checked: false}
            ]
          }
        ]
      }

      assert %{differences: [], compared: %{paired: 5}} = OSA11y.diff(inspector_nodes, os_tree)
    end
  end
end
