Code.require_file("../../../support/desktop/window_states_view.exs", __DIR__)

defmodule GPUI.Native.GesturesE2ETest do
  # Gestures beyond pinch, dispatched through GPUI as the platforms deliver them (#58): a
  # two-finger trackpad swipe (a phased scroll gesture), a long press (a press held before
  # its release) and a finger on a touch screen (GPUI makes a tap a click and a drag a pan).
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop
  alias GPUI.TestSupport.WindowStatesApp

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 3]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-gestures-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    {:ok, desktop: desktop} = Desktop.setup(context, [])
    title = "GPUI Gestures E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, WindowStatesApp, args: %{title: title})
    Inspector.settle(runtime)
    %{runtime: runtime}
  end

  defp scrolled(%{events: events}), do: for(%{event: "scrolled"} <- events, do: :scrolled)

  test "a two-finger swipe scrolls the list the content follows", %{runtime: runtime} do
    # Fingers going up take the content up: the list scrolls down.
    result = Inspector.swipe(runtime, "#list", :up, distance: 90)
    assert %{scrolled: %{offset: [+0.0, 90.0], moved: [+0.0, 90.0]}} = result
    assert scrolled(result) != []

    assert %{scrolled: %{offset: [+0.0, 30.0]}} =
             Inspector.swipe(runtime, "#list", :down, distance: 60, steps: 3)
  end

  test "a long press reaches the app as a press and, after the hold, its release",
       %{runtime: runtime} do
    assert %{held_ms: 700} = Inspector.long_press(runtime, "#pad", duration: 700)
    assert [[:down, pressed], [:up, released]] = Inspector.assigns(runtime).pointer
    assert released - pressed >= 650
  end

  test "a finger's tap is a click and its drag a pan", %{runtime: runtime} do
    assert %{effect: %{assigns_changed: [:taps]}} = Inspector.touch(runtime, "#tap")
    assert %{pass: true} = Inspector.expect(runtime, "#taps", text: "Taps 1")

    # GPUI recognizes taps and pans, not long presses: a held finger is a tap when it lifts.
    assert %{held_ms: 600} = Inspector.long_press(runtime, "#tap", duration: 600, touch: true)
    assert %{pass: true} = Inspector.expect(runtime, "#taps", text: "Taps 2")

    # A finger moving up scrolls down.
    assert %{scrolled: %{offset: [+0.0, 90.0]}} = Inspector.touch(runtime, "#list", by: {0, -90})
  end
end
