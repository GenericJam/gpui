defmodule GPUI.Native.HeadlessNoDisplayE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector.Client
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  import HeadlessProcess, only: [request!: 2, request!: 3]

  @moduletag :e2e
  @moduletag timeout: 240_000

  # Without DISPLAY or WAYLAND_DISPLAY, GPUI runs Linux's own headless platform, whose
  # windows lay out and take inspector input but draw nothing.
  @tag :tmp_dir
  @tag skip: not match?({:unix, :linux}, :os.type()) && "Linux's headless platform"
  test "headless with no display says it can't take screenshots, and why", %{tmp_dir: tmp} do
    title = "GPUI No Display E2E #{System.unique_integer([:positive])}"
    wire = HeadlessProcess.start!(title, tmp, env: [{"DISPLAY", nil}, {"WAYLAND_DISPLAY", nil}])

    assert %{"headless" => true, "screenshot" => false} = request!(wire, "capabilities")
    request!(wire, "settle")
    assert [%{"title" => ^title, "platform" => "headless"}] = request!(wire, "windows")

    # The app works without one: input reaches it and it lays out again.
    request!(wire, "click", %{"target" => %{"role" => "button", "name" => "Count"}})

    assert %{"pass" => true} =
             request!(wire, "expect", %{"target" => "status", "text" => "Count: 1"})

    assert {:error, error} =
             Client.request(wire, "screenshot", %{"path" => Path.join(tmp, "window.png")})

    assert error =~ "screenshots are unavailable here: there is no display"
    assert error =~ "xvfb-run"
  end
end
