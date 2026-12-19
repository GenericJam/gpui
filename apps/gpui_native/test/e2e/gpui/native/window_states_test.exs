Code.require_file("../../../support/desktop/window_states_view.exs", __DIR__)

defmodule GPUI.Native.WindowStatesE2ETest do
  # The window states the inspector drives through the platform window (#57): minimize
  # and restore, maximize, fullscreen, moving a window, and a simulated display scale,
  # each reported in `windows` and heard by the view (`handle_window_event(:state, ...)`);
  # then the same on a headless window, which simulates them.
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop
  alias GPUI.TestSupport.Desktop.HeadlessProcess
  alias GPUI.TestSupport.WindowStatesApp

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 3]
  import HeadlessProcess, only: [request!: 2, request!: 3]

  @moduletag :e2e
  @moduletag timeout: 240_000

  # X11 without a window manager (Xvfb) has nobody to minimize, maximize or make a window
  # fullscreen.
  @needs_window_manager not match?({:unix, :darwin}, :os.type()) &&
                          "the window state needs a window manager"

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-states-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  defp start!(desktop) do
    title = "GPUI Window States E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, WindowStatesApp, args: %{title: title})
    Inspector.settle(runtime)
    runtime
  end

  defp window(runtime), do: runtime |> Inspector.windows() |> hd()
  defp heard(runtime), do: Inspector.assigns(runtime).states

  @tag skip: @needs_window_manager
  test "a minimized window reads as minimized and draws again once restored",
       %{desktop: desktop} do
    runtime = start!(desktop)
    assert %{minimized: false} = window(runtime)

    assert %{minimized: true} = Inspector.minimize(runtime)
    assert %{minimized: true} = window(runtime)

    assert %{minimized: false} = Inspector.restore(runtime)
    assert %{minimized: false} = window(runtime)
    assert %{pass: true} = Inspector.expect(runtime, "#taps", text: "Taps 0")
    assert %{effect: %{assigns_changed: [:taps]}} = Inspector.click(runtime, "#tap")

    assert Enum.any?(heard(runtime), &(&1.minimized == true))
    assert %{minimized: false} = List.last(heard(runtime))
  end

  @tag skip: @needs_window_manager
  test "a maximized window fills its display and goes back to its size", %{desktop: desktop} do
    runtime = start!(desktop)
    %{size: [width, height], maximized: false} = window(runtime)

    assert %{maximized: true, size: [max_width, max_height]} = Inspector.maximize(runtime)
    assert max_width > width and max_height > height
    assert %{maximized: true} = List.last(heard(runtime))

    assert %{maximized: false, size: [^width, ^height]} = Inspector.unmaximize(runtime)
    assert %{maximized: false} = List.last(heard(runtime))
  end

  @tag skip: @needs_window_manager
  test "a window enters and leaves fullscreen", %{desktop: desktop} do
    runtime = start!(desktop)
    %{size: size} = window(runtime)

    assert %{fullscreen: true} = Inspector.fullscreen(runtime, true, timeout: 10_000)
    assert %{fullscreen: true} = window(runtime)
    assert %{fullscreen: true} = List.last(heard(runtime))

    assert %{fullscreen: false} = Inspector.fullscreen(runtime, false, timeout: 10_000)
    # macOS gives the window its size back once the transition ends.
    assert %{pass: true} = Inspector.expect(runtime, "#taps", text: "Taps 0")
    assert %{fullscreen: false, size: ^size} = window(runtime)
    assert %{fullscreen: false} = List.last(heard(runtime))
  end

  test "a window moves to a point, and onto each display", %{desktop: desktop} do
    runtime = start!(desktop)
    %{screen: %{x: x, y: y}, display: display} = window(runtime)
    displays = Inspector.displays(runtime)
    assert Enum.any?(displays, &(&1.id == display))
    assert [%{primary: true} | _] = displays

    to = {x + 40, y + 30}
    assert %{screen: %{x: moved_x, y: moved_y}} = Inspector.move_window(runtime, to)
    assert_in_delta moved_x, x + 40, 2
    assert_in_delta moved_y, y + 30, 2
    assert %{screen: %{x: ^moved_x, y: ^moved_y}} = window(runtime)

    # Centred on each display in turn: on another one where there is one.
    for %{id: id, visible: [left, top, width, height]} <- displays do
      assert %{display: ^id, screen: screen} = Inspector.move_window(runtime, nil, display: id)
      assert screen.x >= left and screen.x + screen.width <= left + width + 1
      assert screen.y >= top and screen.y <= top + height
    end
  end

  test "a simulated display scale reaches the window and its view as the platform's",
       %{desktop: desktop} do
    runtime = start!(desktop)
    %{scale: real, size: size} = window(runtime)
    simulated = if real == 2.0, do: 1.0, else: 2.0

    assert %{scale: ^simulated, simulated: true, dpi: dpi} =
             Inspector.display_scale(runtime, simulated)

    assert dpi == round(96 * simulated)
    assert %{scale: ^simulated, size: ^size} = window(runtime)
    assert %{scale: ^simulated} = List.last(heard(runtime))

    # It draws at the new scale: a capture has that many pixels per point.
    path = Path.join(System.tmp_dir!(), "gpui-scale-#{System.unique_integer([:positive])}.png")
    on_exit(fn -> File.rm(path) end)
    assert %{width: pixels} = Inspector.screenshot(runtime, path)
    assert_in_delta pixels, hd(size) * simulated, 2
    assert %{effect: %{assigns_changed: [:taps]}} = Inspector.click(runtime, "#tap")

    assert %{scale: ^real, simulated: false} = Inspector.display_scale(runtime, :system)
    assert %{scale: ^real, size: ^size} = window(runtime)
    assert %{scale: ^real} = List.last(heard(runtime))
  end

  describe "headless" do
    # Headless mode is per OS process: the app runs in its own and is driven over its
    # inspector endpoint.
    setup do
      title = "GPUI Window States Headless E2E #{System.unique_integer([:positive])}"

      tmp =
        Path.join(System.tmp_dir!(), "gpui-states-headless-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(tmp) end)
      %{wire: HeadlessProcess.start!(title, tmp, app: "window_states_app.exs")}
    end

    defp states(wire), do: request!(wire, "assigns")["states"]

    test "simulates minimizing, maximizing and fullscreen, and moves the window", %{wire: wire} do
      request!(wire, "settle")
      [%{"size" => size, "minimized" => false, "screen" => screen}] = request!(wire, "windows")

      assert %{"minimized" => true} = request!(wire, "minimize")
      assert [%{"minimized" => true, "focused" => false}] = request!(wire, "windows")
      assert %{"minimized" => false} = request!(wire, "restore")

      assert %{"effect" => %{"assigns_changed" => ["taps"]}} =
               request!(wire, "click", %{"target" => "#tap"})

      assert %{"maximized" => true, "size" => maximized} = request!(wire, "maximize")
      assert maximized != size
      assert %{"fullscreen" => true, "size" => fullscreen} = request!(wire, "fullscreen")
      assert fullscreen != size

      assert %{"fullscreen" => false, "maximized" => true} =
               request!(wire, "fullscreen", %{"exit" => true})

      assert %{"maximized" => false, "size" => ^size} = request!(wire, "unmaximize")

      assert [_ | _] = heard = states(wire)
      assert Enum.any?(heard, &(&1["minimized"] == true))
      assert Enum.any?(heard, &(&1["fullscreen"] == true))
      assert %{"maximized" => false, "fullscreen" => false} = List.last(heard)

      x = screen["x"] + 25
      y = screen["y"] + 15
      assert %{"screen" => moved} = request!(wire, "move_window", %{"x" => x, "y" => y})
      assert_in_delta moved["x"], x, 2
      assert_in_delta moved["y"], y, 2
    end

    test "a simulated display scale reaches the headless window", %{wire: wire} do
      request!(wire, "settle")
      [%{"scale" => real}] = request!(wire, "windows")
      simulated = if real == 2.0, do: 1.0, else: 2.0

      assert %{"scale" => ^simulated, "simulated" => true} =
               request!(wire, "display_scale", %{"scale" => simulated})

      assert %{"scale" => ^simulated} = List.last(states(wire))

      assert %{"scale" => ^real, "simulated" => false} =
               request!(wire, "display_scale", %{"scale" => "system"})
    end
  end
end
