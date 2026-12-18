defmodule GPUI.Inspector.AccessibilityTest do
  # The fake display's focus lives in one persistent term.
  use GPUI.Test, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Announcements, Flow, Server}

  # A display that lays out the view's buttons and moves keyboard focus through `stops`
  # on Tab and Shift+Tab as gpui does (wrapping around), except that Tab doesn't leave
  # `trap`; everything else is the in-memory test display.
  defmodule FocusDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    defdelegate start_link(opts), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate sync(display, snapshot), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    @buttons ~w(alpha beta gamma orphan)

    def configure(config),
      do: :persistent_term.put(__MODULE__, Map.merge(%{focus: nil, trap: nil}, config))

    defp config, do: :persistent_term.get(__MODULE__)
    defp put(key, value), do: :persistent_term.put(__MODULE__, Map.put(config(), key, value))

    # Indices follow the view's tree: the viewport (0), its div (1), the buttons, then
    # the status line and its text.
    @impl GPUI.Display
    def inspect_layout(_display, window_id) do
      %{focus: focus} = config()

      buttons =
        for {id, n} <- Enum.with_index(@buttons) do
          %{
            id: id,
            index: n + 2,
            tag: "div",
            x: 10.0,
            y: 10.0 + n * 30,
            width: 80.0,
            height: 24.0,
            order: n + 1,
            features: ["click", "focus"],
            role: "button",
            label: String.capitalize(id),
            text: nil,
            focused: focus == id,
            background: [0.1, 0.1, 0.1, 1.0]
          }
        end

      root = %{
        id: nil,
        index: 1,
        tag: "div",
        x: 0.0,
        y: 0.0,
        width: 400.0,
        height: 300.0,
        order: 0,
        features: [],
        role: nil,
        label: nil,
        text: nil,
        background: [1.0, 1.0, 1.0, 1.0]
      }

      {:ok,
       %{
         window_id: window_id,
         frame: System.unique_integer([:positive, :monotonic]),
         newly_enabled: false,
         width: 400.0,
         height: 300.0,
         elements: [root | buttons],
         focus: focus != nil
       }}
    end

    @impl GPUI.Display
    def inject_input(_display, _window_id, %{kind: "key", key: key})
        when key in ["tab", "shift-tab"] do
      %{stops: stops, focus: focus, trap: trap} = config()
      step = if key == "tab", do: 1, else: -1

      next =
        cond do
          focus != nil and focus == trap ->
            focus

          focus in stops ->
            Enum.at(stops, rem(Enum.find_index(stops, &(&1 == focus)) + step, length(stops)))

          step == 1 ->
            List.first(stops)

          true ->
            List.last(stops)
        end

      put(:focus, next)
    end

    def inject_input(_display, _window_id, %{kind: "blur"}), do: put(:focus, nil)

    def inject_input(_display, _window_id, %{kind: "focus", key: id}) do
      if id in @buttons, do: put(:focus, id), else: {:error, :not_focusable}
    end

    def inject_input(_display, _window_id, _input), do: :ok
  end

  defmodule FormView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <div id="alpha" accessibility_role="button" accessibility_label="Alpha" phx-click="noop" />
        <div id="beta" accessibility_role="button" accessibility_label="Beta" phx-click="noop" />
        <div id="gamma" accessibility_role="button" accessibility_label="Gamma" phx-click="save" />
        <div id="orphan" accessibility_role="button" accessibility_label="Orphan" phx-click="noop" />
        <div id="status" accessibility_role="status" accessibility_live="polite"><text>{assigns.status}</text></div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("save", _event, assigns),
      do: {:noreply, %{assigns | status: "Saved #{assigns.saves + 1}", saves: assigns.saves + 1}}

    def handle_event("noop", _event, assigns), do: {:noreply, assigns}
  end

  defmodule FormApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Form" do
           root(FormView, status: "", saves: 0)
         end
       ]}
    end
  end

  setup do
    FocusDisplay.configure(%{stops: ~w(alpha beta gamma)})
    %{runtime: start_runtime!(FormApp, display: FocusDisplay)}
  end

  defp focused, do: :persistent_term.get(FocusDisplay).focus

  describe "tab order" do
    test "Tab and Shift+Tab from nothing focused, and the focus put back after", %{
      runtime: runtime
    } do
      FocusDisplay.configure(%{stops: ~w(alpha beta gamma), focus: "beta"})

      report = Inspector.tab_order(runtime)
      assert Enum.map(report.stops, & &1.id) == ~w(alpha beta gamma)
      assert Enum.map(report.reverse, & &1.id) == ~w(gamma beta alpha)
      assert %{complete: true, problems: [], restored: true} = report

      assert [%{name: "Alpha", role: "button", rect: [10.0, 10.0, 80.0, 24.0], visible: true} | _] =
               report.stops

      assert focused() == "beta"

      FocusDisplay.configure(%{stops: ~w(alpha beta gamma)})
      assert %{restored: true} = Inspector.tab_order(runtime, reverse: false)
      assert focused() == nil
    end

    test "a trap stops the walk and is named", %{runtime: runtime} do
      FocusDisplay.configure(%{stops: ~w(alpha beta gamma), trap: "beta"})

      assert %{complete: false, problems: [%{kind: "trap", element: %{id: "beta"}}]} =
               Inspector.tab_order(runtime, reverse: false)
    end

    test "expect tab_order matches ids or names, in order", %{runtime: runtime} do
      assert %{pass: true} =
               Inspector.expect(runtime, nil, tab_order: ["alpha", "Beta", "/^gam/i"])

      assert_raise ArgumentError, ~r/expect tab_order .* failed .*observed .*alpha/, fn ->
        Inspector.expect(runtime, nil, %{"tab_order" => ["beta", "alpha", "gamma"]}, timeout: 50)
      end
    end
  end

  describe "releasing focus" do
    test "GPUI.Runtime.blur/2 takes the focus off the window's focused control",
         %{runtime: runtime} do
      FocusDisplay.configure(%{stops: ~w(alpha beta gamma), focus: "beta"})
      assert %{pass: true} = Inspector.expect(runtime, "beta", focused: true)

      assert GPUI.Runtime.blur(runtime, 1) == :ok
      assert %{pass: true} = Inspector.expect(runtime, "beta", focused: false)
      assert focused() == nil
    end
  end

  describe "audit" do
    test "finds the control Tab doesn't reach and the hidden contrast it can't check",
         %{runtime: runtime} do
      audit = Inspector.a11y_audit(runtime, exclude: ["contrast"])
      assert [%{rule: "keyboard", element: %{id: "orphan"}, severity: "error"}] = audit.findings
      assert Enum.map(audit.tab_order.stops, & &1.id) == ~w(alpha beta gamma)

      assert %{pass: true} =
               Inspector.expect(runtime, nil, a11y: %{"max" => 0, "rules" => ["name", "alt"]})

      assert_raise ArgumentError, ~r/keyboard: button "Orphan" #orphan takes focus/, fn ->
        Inspector.expect(runtime, nil, [a11y: [exclude: ["contrast"]]], timeout: 50)
      end
    end
  end

  describe "announcements" do
    test "a live region's new text is recorded and expected, since a mark or cleared",
         %{runtime: runtime} do
      assert %{announcements: [], mark: 0} = Inspector.announcements(runtime)

      GPUI.Test.click(runtime, "save")

      assert %{pass: true, observed: ["Saved 1"]} =
               Inspector.expect(runtime, nil, announced: "saved")

      assert %{announcements: [announcement], mark: mark} = Inspector.announcements(runtime)

      assert %{
               seq: 1,
               politeness: "polite",
               text: "Saved 1",
               previous: "",
               id: "status",
               role: "status"
             } =
               announcement

      GPUI.Test.click(runtime, "save")

      assert %{announcements: [%{text: "Saved 2"}]} =
               Inspector.announcements(runtime, since: mark)

      assert_raise ArgumentError, ~r/expect announced "Saved 1" failed/, fn ->
        Inspector.expect(
          runtime,
          nil,
          %{"announced" => "Saved 1", "exact" => true, "since" => mark},
          timeout: 50
        )
      end

      assert %{announcements: [_, _]} = Inspector.announcements(runtime, clear: true)
      assert %{announcements: [], mark: 2} = Inspector.announcements(runtime)
    end

    test "a one-off announcement is recorded and reaches subscribers", %{runtime: runtime} do
      assert %{announcements: [], mark: mark} = Inspector.announcements(runtime)
      :ok = GPUI.Runtime.subscribe(runtime)
      [%{id: window}] = GPUI.Runtime.windows(runtime)

      :ok = GPUI.Runtime.announce(runtime, window, "Upload failed", :assertive)

      assert_receive {:gpui, ^runtime,
                      %GPUI.Runtime.Update{
                        announcements: [
                          %{window: ^window, text: "Upload failed", politeness: :assertive}
                        ]
                      }}

      assert %{pass: true} = Inspector.expect(runtime, nil, announced: "Upload failed")
      assert %{mark: first_mark} = Inspector.announcements(runtime)

      # The same text again is announced again.
      :ok = GPUI.Runtime.announce(runtime, window, "Upload failed")

      assert %{pass: true} =
               Inspector.expect(runtime, nil, %{
                 "announced" => "Upload failed",
                 "since" => first_mark
               })

      assert %{
               announcements: [
                 %{text: "Upload failed", politeness: "assertive", window: ^window} = first,
                 %{text: "Upload failed", politeness: "polite"}
               ]
             } = Inspector.announcements(runtime, since: mark)

      refute Map.has_key?(first, :id)
    end

    test "a re-render that leaves a live region's text alone announces nothing",
         %{runtime: runtime} do
      assert %{announcements: []} = Inspector.announcements(runtime)
      GPUI.Test.click(runtime, "save")
      assert %{pass: true} = Inspector.expect(runtime, nil, announced: "Saved 1")
      assert %{announcements: [_], mark: mark} = Inspector.announcements(runtime)

      assert {:ok, _snapshot} = GPUI.Runtime.refresh(runtime)
      GPUI.Test.click(runtime, "save")
      assert %{pass: true} = Inspector.expect(runtime, nil, announced: "Saved 2")

      assert %{announcements: [%{text: "Saved 2", previous: "Saved 1"}]} =
               Inspector.announcements(runtime, since: mark)
    end

    test "an update the starting point already holds announces nothing", %{runtime: runtime} do
      assert {:ok, _snapshot, revision} = GPUI.Runtime.subscribe_snapshot(runtime)
      assert revision == GPUI.Runtime.info(runtime).revision

      recorder = Announcements.ensure_started(runtime)
      assert %{announcements: []} = Inspector.announcements(runtime)

      GPUI.Test.click(runtime, "save")

      old = %GPUI.Runtime.Update{
        revision: GPUI.Runtime.info(runtime).revision,
        events: [],
        snapshot: GPUI.Runtime.snapshot!(runtime)
      }

      GPUI.Test.click(runtime, "save")
      assert %{pass: true} = Inspector.expect(runtime, nil, announced: "Saved 2")

      # Delivered late (queued before the recorder's starting point, say): it goes
      # backwards, and is dropped rather than announced again.
      send(recorder, {:gpui, GenServer.whereis(runtime), old})

      assert %{announcements: [%{text: "Saved 1"}, %{text: "Saved 2"}]} =
               Inspector.announcements(runtime)
    end

    test "only regions still there whose text changed to some are announced" do
      region = fn text ->
        %{politeness: "polite", text: text, id: "s", role: "status", window: 1, order: 3}
      end

      before = %{{1, "s"} => region.("Saving")}

      assert [%{text: "Saved", previous: "Saving"}] =
               Announcements.changes(%{{1, "s"} => region.("Saved")}, before)

      assert Announcements.changes(%{{1, "s"} => region.("Saving")}, before) == []
      assert Announcements.changes(%{{1, "s"} => region.("")}, before) == []
      # A region that appears with its text in it says nothing.
      assert Announcements.changes(%{{1, "new"} => region.("Hello")}, before) == []
    end

    test "live regions are found by accessibility_live or the status role" do
      tree = %{
        type: :div,
        attrs: %{},
        children: [
          %{
            type: :div,
            attrs: %{
              id: "alert",
              accessibility_role: "group",
              accessibility_live: "assertive",
              accessibility_label: "Disk full"
            },
            children: []
          },
          %{
            type: :div,
            attrs: %{accessibility_role: "status"},
            children: [%{type: :text, attrs: %{}, children: ["  Ready \n now "]}]
          },
          %{type: :div, attrs: %{id: "plain"}, children: ["Not live"]}
        ]
      }

      regions = Announcements.regions(%{windows: [%{id: 7, root: %{tree: tree}}]})

      assert %{
               {7, "alert"} => %{politeness: "assertive", text: "Disk full", role: "group"},
               {7, 2} => %{politeness: "polite", text: "Ready now", role: "status"}
             } = regions

      assert map_size(regions) == 2
    end
  end

  describe "endpoint" do
    test "the commands map onto the inspector and clearing announcements replays", %{
      runtime: runtime
    } do
      assert %{stops: [_, _, _]} = Server.run(runtime, "tab_order", %{"reverse" => false})
      assert %{findings: [_]} = Server.run(runtime, "a11y_audit", %{"rules" => ["keyboard"]})
      assert %{announcements: []} = Server.run(runtime, "announcements", %{"clear" => true})

      assert %{pass: true} =
               Server.run(runtime, "expect", %{"tab_order" => ["alpha", "beta", "gamma"]})

      names = Enum.map(Server.specs(), & &1.name)
      assert Enum.all?(~w(tab_order a11y_audit announcements), &(&1 in names))
      assert Flow.replayable?("announcements", %{"clear" => true})
      refute Flow.replayable?("announcements", %{})
      refute Flow.replayable?("a11y_audit", %{})
    end
  end
end
