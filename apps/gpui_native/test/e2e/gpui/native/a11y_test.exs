defmodule GPUI.Native.A11yE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # Deliberately good and bad controls: a labelled input and one with only a placeholder,
  # a named button and an unnamed one, a checkbox without its state, a click handler
  # without a role, faint text, a Tab stop outside the window, and a status line that
  # says when the form was saved.
  defmodule FormView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="relative flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.input id="email" label="Email" value={assigns.email} phx-change="email_changed" />
        <text_input id="search" class="w-[200px] h-[28px]" value={assigns.search} placeholder="Search" phx-change="searched" />
        <div id="save" accessibility_role="button" phx-click="save" class="w-[120px] h-[32px] bg-blue-700 text-white">
          <text>Save</text>
        </div>
        <div id="icon" accessibility_role="button" phx-click="noop" class="w-[24px] h-[24px] bg-slate-300" />
        <div id="agree" accessibility_role="checkbox" accessibility_label="Agree" phx-click="noop" class="h-[24px]">
          <text>Agree</text>
        </div>
        <div id="fake" phx-click="noop" class="h-[24px]"><text>Click me</text></div>
        <text id="faint" class="text-slate-300">Faint print</text>
        <div id="ghost" accessibility_role="button" accessibility_label="Ghost" phx-click="noop" class="absolute left-[-400px] top-[10px] w-[80px] h-[24px]" />
        <div id="status" accessibility_role="status" accessibility_live="polite" class="h-[24px]">
          <text>{assigns.status}</text>
        </div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("save", _event, assigns),
      do: {:noreply, %{assigns | status: "Saved #{assigns.email}"}}

    def handle_event("email_changed", %{value: email}, assigns),
      do: {:noreply, %{assigns | email: email}}

    def handle_event("searched", %{value: search}, assigns),
      do: {:noreply, %{assigns | search: search}}

    def handle_event("noop", _event, assigns), do: {:noreply, assigns}
  end

  defmodule FormApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI A11y E2E #{System.unique_integer([:positive])}" do
           size(420, 460)
           root(FormView, email: "ada@example.com", search: "", status: "")
         end
       ]}
    end
  end

  # A page behind a modal dialog: a badge with its own background, a disabled button
  # (exempt from contrast) and the dialog's two buttons, which keep Tab to themselves.
  defmodule ModalView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <text id="badge" class="bg-black text-white">Badge</text>
        <UI.button id="later" label="Later" disabled={true} />
        <UI.button id="ask" label="Ask" phx-click="ask" />
        <UI.Overlay.dialog id="ask-dialog" open={assigns.asking} title="Sure?" width={300} phx-change="ask_changed">
          <:content>
            <div class="flex gap-2">
              <div id="ask-no" accessibility_role="button" phx-click="answered" class="w-[60px] h-[28px] bg-slate-200"><text>No</text></div>
              <div id="ask-yes" accessibility_role="button" phx-click="answered" class="w-[60px] h-[28px] bg-slate-200"><text>Yes</text></div>
            </div>
          </:content>
        </UI.Overlay.dialog>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("ask", _event, assigns), do: {:noreply, %{assigns | asking: true}}

    def handle_event("ask_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | asking: open}}

    def handle_event("answered", _event, assigns), do: {:noreply, %{assigns | asking: false}}
  end

  defmodule ModalApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI A11y Modal E2E #{System.unique_integer([:positive])}" do
           size(420, 360)
           root(ModalView, asking: false)
         end
       ]}
    end
  end

  setup %{desktop: desktop} = context do
    # Component themes outlive runtimes; reproduce a preceding dark-themed test.
    if context[:dark_predecessor] do
      previous = start_runtime!(desktop, app: ModalApp, display_opts: [theme: :dark])
      Desktop.stop_process(previous)
    end

    runtime =
      start_runtime!(desktop,
        app: context[:app] || FormApp,
        display_opts: [theme: :light]
      )

    Inspector.settle(runtime)
    %{runtime: runtime}
  end

  test "Tab visits every control once in both directions; the stop outside the window is named",
       %{runtime: runtime} do
    Inspector.focus(runtime, "save")
    order = Inspector.tab_order(runtime)

    assert Enum.map(order.stops, & &1.id) == ~w(email search save icon agree ghost)
    assert Enum.map(order.reverse, & &1.id) == ~w(ghost agree icon save search email)
    assert %{complete: true, restored: true} = order
    assert [%{kind: "hidden", element: %{id: "ghost"}, message: message}] = order.problems
    assert message =~ "outside the 420.0×460.0 window"
    assert %{pass: true} = Inspector.expect(runtime, "save", focused: true)

    assert %{pass: true} =
             Inspector.expect(runtime, nil, tab_order: ~w(Email search Save icon Agree ghost))
  end

  test "Tab into a text input types into it; Shift+Tab leaves the component input",
       %{runtime: runtime} do
    Inspector.focus(runtime, "email")
    Inspector.press(runtime, "tab")
    assert %{pass: true} = Inspector.expect(runtime, "search", focused: true)
    Inspector.type(runtime, "rust")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:search], equals: "rust")

    Inspector.press(runtime, "shift-tab")
    assert %{pass: true} = Inspector.expect(runtime, "email", focused: true)
    Inspector.press(runtime, "shift-tab")
    assert %{pass: true} = Inspector.expect(runtime, "ghost", focused: true)
  end

  test "the audit names each bad control with its rule and leaves the good ones alone",
       %{runtime: runtime} do
    audit = Inspector.a11y_audit(runtime)

    assert Enum.sort(Enum.map(audit.findings, &{&1.rule, &1.element[:id]})) ==
             Enum.sort([
               {"name", "icon"},
               {"state", "agree"},
               {"role", "fake"},
               {"contrast", "faint"},
               {"label", "search"},
               {"focus_hidden", "ghost"}
             ])

    faint = Enum.find(audit.findings, &(&1.rule == "contrast"))
    assert %{source: "style", foreground: "#cbd5e1", background: "#ffffff", required: 4.5} = faint
    assert faint.ratio < 1.6
    assert audit.counts == %{"error" => 5, "warning" => 1}

    assert %{pass: true} = Inspector.expect(runtime, nil, a11y: %{max: 0, within: "save"})

    assert_raise ArgumentError, ~r/contrast: text "Faint print" #faint has contrast/, fn ->
      Inspector.expect(runtime, nil, [a11y: [rules: ["contrast"]]], timeout: 200)
    end
  end

  test "a status line's new text is announced, politely", %{runtime: runtime} do
    assert %{announcements: []} = Inspector.announcements(runtime, clear: true)
    Inspector.click(runtime, "save")

    assert %{pass: true} = Inspector.expect(runtime, nil, announced: "Saved ada@example.com")

    assert %{announcements: [%{politeness: "polite", id: "status", previous: ""}]} =
             Inspector.announcements(runtime)
  end

  @tag app: ModalApp, dark_predecessor: true
  test "a badge's own background and a disabled button raise no contrast finding",
       %{runtime: runtime} do
    Inspector.hover(runtime, "ask")

    assert %{findings: [], contrast: %{style: style, pixels: 1, unchecked: []}} =
             Inspector.a11y_audit(runtime, rules: ["contrast"])

    assert style >= 1
  end

  @tag app: ModalApp
  test "with a modal open, Tab is walked inside it and the page behind is left out",
       %{runtime: runtime} do
    Inspector.click(runtime, "ask")
    assert [%{id: "ask-dialog"}] = Inspector.dialogs(runtime)

    order = Inspector.tab_order(runtime)
    assert %{complete: true, modal: %{id: "ask-dialog", title: "Sure?"}} = order
    # The dialog's own close button has an id of its own, and the dialog is a stop itself:
    # every stop is named.
    assert Enum.map(order.stops, & &1[:id]) == ~w(ask-no ask-yes ask-dialog-close ask-dialog)
    assert order.problems == []

    assert %{findings: []} =
             Inspector.a11y_audit(runtime, rules: ~w(keyboard focus_trap focus_hidden))
  end
end
