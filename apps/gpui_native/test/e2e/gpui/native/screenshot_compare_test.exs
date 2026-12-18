defmodule GPUI.Native.ScreenshotCompareE2ETest do
  # Screenshot assertions against a real headless app, over its inspector endpoint: the
  # baseline written on the first run, an unchanged window passing, a changed one
  # failing with expected/actual/diff images in the trace, a mask hiding the change and
  # update mode rewriting the baseline.
  use ExUnit.Case, async: false

  import GPUI.TestSupport.Desktop.HeadlessProcess, only: [request!: 2, request!: 3]

  alias GPUI.Inspector.{Client, PNG, Screenshot}
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  @moduletag :e2e
  @moduletag timeout: 240_000

  # Headless mode is per OS process, so the app runs in its own (`mix run`, this MIX_ENV,
  # already compiled).
  setup do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-screenshot-e2e-#{id}")
    baselines = Path.join(tmp, "baselines")
    # Registered first, so it runs after the app is gone.
    on_exit(fn -> File.rm_rf(tmp) end)

    wire =
      HeadlessProcess.start!("GPUI Screenshot E2E #{id}", tmp,
        env: [{"GPUI_SCREENSHOTS_DIR", baselines}]
      )

    %{wire: wire, tmp: tmp, baselines: baselines}
  end

  test "a window's screenshot is kept as a baseline and later runs are compared with it",
       %{wire: wire, tmp: tmp, baselines: baselines} do
    request!(wire, "settle")
    # One baseline per display scale: `form-<platform>@2x.png` on a 2× display.
    [%{"scale" => scale}] = request!(wire, "windows")
    baseline = Screenshot.baseline_path("form", baselines, scale)

    # First run: no baseline, so the capture becomes it and the assertion fails.
    assert {:error, error} = Client.request(wire, "expect", %{"screenshot" => "form"})
    assert error =~ "there was no baseline"
    assert error =~ baseline

    # The capture as the image crate wrote it, decoded here as the native decoder does.
    png = File.read!(baseline)
    assert %{width: width, height: height, pixels: pixels} = PNG.decode!(png)
    assert {:ok, ^width, ^height, ^pixels} = GPUI.Native.Backend.decode_image(png)
    assert {width, height} == {round(420 * scale), round(360 * scale)}

    # Unchanged: it passes, and so does an element's own screenshot from its second run.
    assert %{"pass" => true, "updated" => false, "observed" => %{"diff_pixels" => 0}} =
             request!(wire, "expect", %{"screenshot" => "form"})

    # Animations were finished for the capture and the clock runs again after.
    assert %{"state" => "running"} = request!(wire, "clock")

    card = %{"target" => "card", "screenshot" => "card"}
    assert {:error, _no_baseline} = Client.request(wire, "expect", card)
    assert %{"pass" => true} = request!(wire, "expect", card)

    # A change fails, with the baseline, the capture and their difference in the trace.
    trace = Path.join(tmp, "trace")
    request!(wire, "trace_start", %{"path" => trace})
    request!(wire, "click", %{"target" => %{"role" => "button", "name" => "Count"}})
    # Only the status line changes: the pointer leaves the button and focus goes.
    request!(wire, "move", %{"target" => [410, 350]})
    request!(wire, "blur")
    request!(wire, "expect", %{"target" => "status", "text" => "Count: 1"})

    assert {:error, error} =
             Client.request(wire, "expect", %{"screenshot" => "form", "timeout" => 2_000})

    request!(wire, "trace_stop")
    assert error =~ ~r/\d+ pixels \([0-9.]+%\) differ from the baseline, 0 allowed/
    assert {:ok, %{steps: steps}} = GPUI.Inspector.Trace.read(trace)
    compared = List.last(steps)

    assert %{"expected" => expected, "actual" => actual, "diff" => diff} =
             compared["screenshots"]

    assert File.read!(Path.join(trace, expected)) == png
    assert %{pixels: changed} = PNG.decode!(File.read!(Path.join(trace, actual)))
    refute changed == pixels
    assert error =~ Path.join(trace, diff)
    assert File.read!(Path.join(trace, "index.html")) =~ ~s(<img src="#{diff}")

    # The differences are the status line's: red inside it, none outside.
    [status] = request!(wire, "find", %{"query" => %{"test_id" => "status"}})
    diff_image = PNG.decode!(File.read!(Path.join(trace, diff)))
    red = red_pixels(diff_image)
    assert red != []

    assert Enum.all?(red, fn {x, y} -> inside?({x / scale, y / scale}, status) end),
           "differences outside the status line #{inspect(status)}"

    # Masking the status line hides the change.
    assert %{"pass" => true} =
             request!(wire, "expect", %{"screenshot" => "form", "mask" => ["status"]})

    # Update mode takes the window as it is now as the baseline.
    assert %{"pass" => true, "updated" => true} =
             request!(wire, "expect", %{"screenshot" => "form", "update" => true})

    refute File.read!(baseline) == png
    assert %{"pass" => true} = request!(wire, "expect", %{"screenshot" => "form"})
  end

  defp red_pixels(%{width: width, pixels: pixels}) do
    for <<r, g, b, _a <- pixels>>, reduce: {0, []} do
      {index, red} ->
        red =
          if {r, g, b} == {255, 0, 0},
            do: [{rem(index, width), div(index, width)} | red],
            else: red

        {index + 1, red}
    end
    |> elem(1)
  end

  # A pixel's top-left in points, inside the element's box widened by one point for
  # rounding at its edges.
  defp inside?({x, y}, %{"x" => left, "y" => top, "width" => w, "height" => h}),
    do: x >= left - 1 and x <= left + w + 1 and y >= top - 1 and y <= top + h + 1
end
