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

  setup %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: RenameApp)
    Inspector.settle(runtime)
    Inspector.click(runtime, "open")
    assert [%{id: "rename", title: "Rename"}] = Inspector.dialogs(runtime)
    %{runtime: runtime}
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

    assert Enum.map(order.stops, & &1.id) ==
             ~w(rename-name rename-cancel rename-save rename-close)

    assert Enum.map(order.reverse, & &1.id) ==
             ~w(rename-close rename-save rename-cancel rename-name)

    assert order.problems == []

    Inspector.focus(runtime, "rename-save")

    assert %{focused: ~s(button "Close" #rename-close)} = Inspector.press(runtime, "tab")
    assert [%{focused: true}] = Inspector.find(runtime, test_id: "rename-close")
  end
end
