defmodule GPUI.Native.DialogInspectorE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 60_000

  setup context do
    endpoint =
      Path.join(
        System.tmp_dir!(),
        "gpui-dialog-inspect-#{System.unique_integer([:positive])}.json"
      )

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  # A page with a rename dialog the app opens, then a footer after it in the tree.
  defmodule RenameView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.button id="open" label="Rename" phx-click="open" />
        <UI.Overlay.dialog id="rename" open={assigns.open} title="Rename" width={320} phx-change="changed">
          <:content>
            <div class="flex flex-col gap-2">
              <UI.input id="rename-name" label="Name" value="Draft" phx-change="named" />
              <div class="flex gap-2">
                <UI.button id="rename-cancel" label="Cancel" phx-click="close" />
                <UI.button id="rename-save" label="Save" phx-click="close" />
              </div>
            </div>
          </:content>
        </UI.Overlay.dialog>
        <text id="footer">Footer</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("open", _event, assigns), do: {:noreply, %{assigns | open: true}}
    def handle_event("named", _event, assigns), do: {:noreply, assigns}
    def handle_event("close", _event, assigns), do: {:noreply, %{assigns | open: false}}
    def handle_event("changed", %{value: open}, assigns), do: {:noreply, %{assigns | open: open}}
  end

  defmodule RenameApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Dialog Inspector E2E #{System.unique_integer([:positive])}" do
           size(480, 420)
           root(RenameView, open: false)
         end
       ]}
    end
  end

  # A notice with nothing to Tab to: no close button, only text.
  defmodule NoticeView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.button id="open" label="Notice" phx-click="open" />
        <UI.Overlay.dialog id="notice" open={assigns.open} title="Notice" close_button={false} width={320} phx-change="changed">
          <:content>
            <text>Saved.</text>
          </:content>
        </UI.Overlay.dialog>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("open", _event, assigns), do: {:noreply, %{assigns | open: true}}
    def handle_event("changed", %{value: open}, assigns), do: {:noreply, %{assigns | open: open}}
  end

  defmodule NoticeApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Dialog Notice E2E #{System.unique_integer([:positive])}" do
           size(480, 420)
           root(NoticeView, open: false)
         end
       ]}
    end
  end

  setup %{desktop: desktop} = context do
    runtime = start_runtime!(desktop, app: context[:app] || RenameApp)
    Inspector.settle(runtime)
    Inspector.click(runtime, context[:opener] || "open")
    assert [_dialog] = Inspector.dialogs(runtime)
    %{runtime: runtime}
  end

  test "the dialog has focus as it opens, and tab_order leaves it there",
       %{runtime: runtime} do
    assert [%{focused: true}] = Inspector.find(runtime, test_id: "rename")
    assert %{restored: true} = Inspector.tab_order(runtime)
    assert [%{focused: true}] = Inspector.find(runtime, test_id: "rename")
  end

  @tag app: NoticeApp
  test "a dialog with nothing to Tab to keeps focus through Tab and Shift+Tab; Escape closes it",
       %{runtime: runtime} do
    for key <- ["tab", "shift-tab"] do
      assert %{focused: ~s(dialog "Notice" #notice)} = Inspector.press(runtime, key)
    end

    Inspector.press(runtime, "escape")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:open], equals: false)
  end

  test "an open dialog is a modal node holding its controls and its close button, by id",
       %{runtime: runtime} do
    snapshot = Inspector.aria_snapshot(runtime, within: "rename").snapshot

    assert snapshot =~ ~r/^- dialog "Rename" #rename \[modal(, focused)?\]:\n/
    assert snapshot =~ ~s(  - textbox "Name" #rename-name: Draft\n)
    assert snapshot =~ ~s(  - button "Cancel" #rename-cancel\n)
    assert snapshot =~ ~s(  - button "Save" #rename-save\n)
    assert String.ends_with?(snapshot, ~s(  - button "Close" #rename-close\n))

    assert [%{role: "dialog", name: "Rename"}] = Inspector.find(runtime, test_id: "rename")
    assert [%{text: "Footer"}] = Inspector.find(runtime, test_id: "footer")

    # Its close button is a target like any control.
    Inspector.click(runtime, "rename-close")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:open], equals: false)
  end

  test "Tab walks the dialog's controls, each named, and says where focus went",
       %{runtime: runtime} do
    order = Inspector.tab_order(runtime)
    assert %{complete: true, modal: %{id: "rename"}} = order

    # The dialog itself is a stop (it keeps the focus trap when there is nothing else).
    assert Enum.map(order.stops, & &1.id) ==
             ~w(rename-name rename-cancel rename-save rename-close rename)

    assert Enum.map(order.reverse, & &1.id) ==
             ~w(rename rename-close rename-save rename-cancel rename-name)

    assert order.problems == []

    Inspector.focus(runtime, "rename-save")

    assert %{focused: ~s(button "Close" #rename-close)} = Inspector.press(runtime, "tab")
    assert [%{focused: true}] = Inspector.find(runtime, test_id: "rename-close")
  end

  defmodule NestedView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.button id="open-outer" label="Open Outer" phx-click="open_outer" />
        <UI.Overlay.dialog id="outer" open={assigns.outer} title="Outer" width={360} phx-change="outer_changed">
          <:content>
            <div class="flex flex-col gap-2">
              <UI.button id="open-inner" label="Open Inner" phx-click="open_inner" />
              <UI.Overlay.dialog id="inner" open={assigns.inner} title="Inner" width={260} phx-change="inner_changed">
                <:content>
                  <div class="flex flex-col gap-2">
                    <text id="inner-text">Inside Inner</text>
                    <UI.button id="inner-ok" label="Inner OK" phx-click="close_inner" />
                  </div>
                </:content>
              </UI.Overlay.dialog>
            </div>
          </:content>
        </UI.Overlay.dialog>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("open_outer", _event, assigns), do: {:noreply, %{assigns | outer: true}}
    def handle_event("open_inner", _event, assigns), do: {:noreply, %{assigns | inner: true}}
    def handle_event("close_inner", _event, assigns), do: {:noreply, %{assigns | inner: false}}

    def handle_event("outer_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | outer: open, inner: open and assigns.inner}}

    def handle_event("inner_changed", %{value: open}, assigns),
      do: {:noreply, %{assigns | inner: open}}
  end

  defmodule NestedApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Nested Dialog E2E #{System.unique_integer([:positive])}" do
           size(520, 440)
           root(NestedView, outer: false, inner: false)
         end
       ]}
    end
  end

  @tag app: NestedApp, opener: "open-outer"
  test "nested dialogs each keep their own layer, absolute tree positions and modal order",
       %{runtime: runtime} do
    assert [%{id: "outer"}] = Inspector.find(runtime, test_id: "outer")
    assert [%{id: "open-inner"}] = Inspector.find(runtime, test_id: "open-inner")

    Inspector.click(runtime, "open-inner")

    assert [%{id: "inner", role: "dialog", name: "Inner"}] =
             Inspector.find(runtime, test_id: "inner")

    assert [%{id: "inner-ok"}] = Inspector.find(runtime, test_id: "inner-ok")
    assert [%{text: "Inside Inner"}] = Inspector.find(runtime, test_id: "inner-text")

    # Inner is the topmost modal dialog.
    order = Inspector.tab_order(runtime)
    assert %{modal: %{id: "inner"}} = order
    assert Enum.map(order.stops, & &1.id) == ~w(inner-ok inner-close inner)

    # Closing inner returns to outer without dropping outer's controls.
    Inspector.click(runtime, "inner-close")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:inner], equals: false)
    assert Inspector.find(runtime, test_id: "inner") == []
    assert [%{id: "outer"}] = Inspector.find(runtime, test_id: "outer")
    assert [%{id: "open-inner"}] = Inspector.find(runtime, test_id: "open-inner")
  end

  # A centred dialog whose content grows by 20 lines at a time, or one at the top.
  defmodule PlacedView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.button id="open" label="Open" phx-click="open" />
        <UI.Overlay.dialog id="placed" open={assigns.open} title="Placed" position={assigns.position} width={500} phx-change="changed">
          <:content>
            <div class="flex flex-col gap-2">
              <UI.button id="more" label="More" phx-click="more" />
              {for line <- 1..assigns.lines//1, do: line(line)}
              <UI.button id="last" label="Last" phx-click="more" />
            </div>
          </:content>
        </UI.Overlay.dialog>
      </div>
      """
    end

    defp line(number) do
      assigns = %{number: number}
      ~GPUI"<text>Line {assigns.number}</text>"
    end

    @impl GPUI.View
    def handle_event("open", _event, assigns), do: {:noreply, %{assigns | open: true}}
    def handle_event("changed", %{value: open}, assigns), do: {:noreply, %{assigns | open: open}}

    def handle_event("more", _event, assigns),
      do: {:noreply, %{assigns | lines: assigns.lines + 20}}
  end

  defmodule CenteredApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Centered Dialog E2E #{System.unique_integer([:positive])}" do
           size(960, 600)
           root(PlacedView, open: false, lines: 0, position: "center")
         end
       ]}
    end
  end

  defmodule TopApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Top Dialog E2E #{System.unique_integer([:positive])}" do
           size(960, 600)
           root(PlacedView, open: false, lines: 0, position: "top")
         end
       ]}
    end
  end

  @tag app: CenteredApp
  test "a centred dialog stays in the middle of the window and inside it",
       %{runtime: runtime} do
    small = placed(runtime)
    assert small.width == 500
    assert_centered(small, {960, 600})

    # A press on its title or bottom padding gives the dialog the focus, as at the top.
    for {x, y} <- [{100, 24}, {100, small.height - 6}] do
      Inspector.focus(runtime, "more")
      assert [%{focused: true}] = Inspector.find(runtime, test_id: "more")
      Inspector.click(runtime, {small.x + x, small.y + y})
      assert [%{focused: true}] = Inspector.find(runtime, test_id: "placed")
    end

    # Another window size, then one narrower than the dialog's own width.
    Inspector.resize(runtime, {800, 500})
    assert_centered(placed(runtime), {800, 500})
    Inspector.resize(runtime, {420, 500})
    narrow = placed(runtime)
    assert narrow.width == 420 - 2 * 16
    assert_centered(narrow, {420, 500})

    # Shorter than a dialog's usual minimum height.
    Inspector.resize(runtime, {420, 100})
    short = placed(runtime)
    assert short.height == 100 - 2 * 16
    assert_centered(short, {420, 100})
    Inspector.resize(runtime, {960, 600})

    # Content taller than the window: the dialog stops short of its edges and scrolls.
    Inspector.click(runtime, "more")
    Inspector.click(runtime, "more")
    tall = placed(runtime)
    assert tall.height == 600 - 2 * 16
    assert_centered(tall, {960, 600})
    refute Inspector.find(runtime, test_id: "last") |> hd() |> Map.fetch!(:visible)
    Inspector.scroll(runtime, "placed", {0, 2000})
    Inspector.settle(runtime)
    [last] = Inspector.find(runtime, test_id: "last")
    assert last.visible
    assert last.y + last.height < tall.y + tall.height
  end

  @tag app: TopApp
  test "a dialog opens near the top without a position of its own", %{runtime: runtime} do
    panel = placed(runtime)
    assert_in_delta panel.y, 600 / 10, 1.5
    assert_in_delta panel.x, (960 - 500) / 2, 1.5
  end

  defp placed(runtime) do
    Inspector.clock(runtime, :finish)
    Inspector.settle(runtime)
    [panel] = Inspector.find(runtime, test_id: "placed")
    # The clock is the application's, which the next test shares.
    Inspector.clock(runtime, :resume)
    # Its box is what the panel's 1 point border leaves.
    %{x: panel.x - 1, y: panel.y - 1, width: panel.width + 2, height: panel.height + 2}
  end

  defp assert_centered(panel, {width, height}) do
    assert_in_delta panel.x + panel.width / 2, width / 2, 1
    assert_in_delta panel.y + panel.height / 2, height / 2, 1
  end
end
