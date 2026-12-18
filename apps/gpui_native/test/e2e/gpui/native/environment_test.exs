defmodule GPUI.Native.EnvironmentE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.PNG
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # A swatch themed by the appearance the window reports, and a text input.
  defmodule ThemedView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class={"flex flex-col w-full h-full gap-3 p-4 #{surface(assigns.mode)}"}>
        <div id="swatch" class={"w-[120px] h-[60px] #{swatch(assigns.mode)}"} />
        <text id="mode">Appearance {assigns.mode}</text>
        <UI.input id="name" label="Name" value={assigns.name} phx-change="name_changed" />
      </div>
      """
    end

    defp surface(:dark), do: "bg-slate-900 text-white"
    defp surface(_light), do: "bg-white text-slate-900"
    defp swatch(:dark), do: "bg-black"
    defp swatch(_light), do: "bg-[#f0f0f0]"

    @impl GPUI.View
    def handle_event("name_changed", %{value: name}, assigns),
      do: {:noreply, %{assigns | name: name}}

    @impl GPUI.View
    def handle_window_event(:appearance, %{value: mode}, assigns),
      do: {:noreply, %{assigns | mode: mode}}

    def handle_window_event(_event, _payload, assigns), do: {:noreply, assigns}
  end

  defmodule ThemedApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(360, 240)
           root(ThemedView, mode: nil, name: "")
         end
       ]}
    end
  end

  test "a simulated appearance reaches the windows as a system change does, OS untouched",
       %{desktop: desktop} do
    runtime = start(desktop)
    # The appearance is the native application's: follow the system again for later tests.
    on_exit(fn ->
      {:ok, native} = GPUI.Native.Backend.start_runtime()
      GPUI.Native.Backend.appearance(native, "system")
      GPUI.Native.Backend.stop_runtime(native)
    end)

    %{appearance: system, simulated: false} = Inspector.appearance(runtime)
    other = if system == :dark, do: :light, else: :dark
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:mode], equals: system)

    assert %{appearance: ^other, simulated: true} = Inspector.appearance(runtime, other)
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:mode], equals: other)
    assert swatch(runtime) == other

    assert %{appearance: ^system, simulated: false} = Inspector.appearance(runtime, :system)
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:mode], equals: system)
    assert swatch(runtime) == system
  end

  test "the clipboard is set for the app to paste and read after the app copies",
       %{desktop: desktop} do
    runtime = start(desktop)

    assert %{text: "Grace Hopper"} = Inspector.clipboard(runtime, {:set, "Grace Hopper"})
    Inspector.press(runtime, "primary-v", target: "name")
    assert %{pass: true} = Inspector.expect(runtime, "name", value: "Grace Hopper")

    assert %{pass: true} =
             Inspector.expect(runtime, nil, assigns: [:name], equals: "Grace Hopper")

    Inspector.fill(runtime, "name", "Ada Lovelace")
    Inspector.press(runtime, "primary-a", target: "name")

    # The field copies without telling the app; the verdict says what happened.
    assert %{events: [], effect: %{verdict: "copied to the clipboard"}} =
             Inspector.press(runtime, "primary-c", target: "name")

    assert %{text: "Ada Lovelace"} = Inspector.clipboard(runtime)

    assert %{text: nil} = Inspector.clipboard(runtime, :clear)
    assert %{text: nil} = Inspector.clipboard(runtime, :get)
  end

  defp start(desktop) do
    title = "GPUI Environment E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: ThemedApp, args: %{title: title})
    Inspector.settle(runtime)
    runtime
  end

  # The swatch's middle pixel: black when dark, near-white when light.
  defp swatch(runtime) do
    %{png: png} = Inspector.screenshot(runtime, nil, target: "swatch")
    %{width: width, height: height, pixels: pixels} = PNG.decode!(png)
    offset = (div(height, 2) * width + div(width, 2)) * 4
    <<_::binary-size(^offset), red, green, blue, _alpha, _::binary>> = pixels
    if red + green + blue < 3 * 64, do: :dark, else: :light
  end
end
