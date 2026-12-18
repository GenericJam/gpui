defmodule GPUI.Native.TextFieldsE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 60_000

  @full "Taxes and other documents"

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-text-fields-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  defmodule FieldsView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-4 gap-3 bg-white text-black">
        <div class="flex w-[300px]">
          <GPUI.UI.input
            id="name"
            label="Name"
            value={assigns.name}
            multiline={true}
            max_lines={3}
            phx-change="named"
            phx-submit="saved"
          />
        </div>
        <div class="flex gap-2">
          <button id="place" class="w-[80px]" title="Taxes and other documents" phx-click="pick">
            <text id="place-label" class="truncate">Taxes and other documents</text>
          </button>
          <button id="desktop" phx-click="pick"><text id="desktop-label">Desktop</text></button>
        </div>
        <text id="saved">Saved: {inspect(assigns.saved)}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("named", %{value: name}, assigns), do: {:noreply, %{assigns | name: name}}
    def handle_event("saved", %{value: name}, assigns), do: {:noreply, %{assigns | saved: name}}
    def handle_event("pick", _event, assigns), do: {:noreply, assigns}
  end

  defmodule FieldsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Text Fields E2E #{System.unique_integer([:positive])}" do
           size(420, 320)
           root(FieldsView, name: "", saved: nil)
         end
       ]}
    end
  end

  test "the inspector fills and types into a multi-line input; Enter submits it",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: FieldsApp)
    Inspector.settle(runtime)

    name = [role: "textbox", name: "Name"]
    assert %{value: "Invoice"} = Inspector.fill(runtime, name, "Invoice")
    assert Inspector.assigns(runtime).name == "Invoice"

    Inspector.press(runtime, "shift-enter")
    Inspector.type(runtime, "7")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:name], equals: "Invoice\n7")

    Inspector.press(runtime, "enter")
    assert %{pass: true} = Inspector.expect(runtime, "saved", text: ~s(Saved: "Invoice\\n7"))
    assert Inspector.assigns(runtime).name == "Invoice\n7"
  end

  test "a label drawn truncated reads in full, marked truncated", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: FieldsApp)
    Inspector.settle(runtime)

    assert [%{text: @full, truncated: true}] = Inspector.find(runtime, test_id: "place-label")
    assert [%{text: "Desktop"} = whole] = Inspector.find(runtime, test_id: "desktop-label")
    refute Map.has_key?(whole, :truncated)

    # The button is named by the whole label, as a screen reader hears it.
    assert Inspector.aria_snapshot(runtime, within: "place").snapshot =~
             ~s(- button "#{@full}" #place)
  end
end
