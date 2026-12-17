defmodule GPUI.Native.ScreenshotCompareE2ETest do
  # Screenshot assertions against a real headless app, over its inspector endpoint: the
  # baseline written on the first run, an unchanged window passing, a changed one
  # failing with expected/actual/diff images in the trace, a mask hiding the change and
  # update mode rewriting the baseline.
  use ExUnit.Case, async: false

  alias GPUI.Inspector.{Client, PNG, Screenshot}

  @moduletag :e2e
  @moduletag timeout: 240_000

  @project_root Mix.Project.project_file() |> Path.dirname()
  @app Path.join(@project_root, "test/support/desktop/headless_app.exs")
  @umbrella_root Path.expand("../..", @project_root)
  @startup_timeout 120_000

  # Headless mode is per OS process, so the app runs in its own (`mix run`, this MIX_ENV,
  # already compiled).
  setup do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-screenshot-e2e-#{id}")
    endpoint = Path.join(tmp, "endpoint.json")
    baselines = Path.join(tmp, "baselines")

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: @umbrella_root,
        args: ["run", "--no-compile", "--no-halt", @app],
        env: [
          {~c"MIX_ENV", to_charlist(Mix.env())},
          {~c"GPUI_HEADLESS", ~c"1"},
          {~c"GPUI_INSPECT", ~c"1"},
          {~c"GPUI_INSPECT_FILE", to_charlist(endpoint)},
          {~c"GPUI_HEADLESS_E2E_TITLE", to_charlist("GPUI Screenshot E2E #{id}")},
          {~c"GPUI_HEADLESS_E2E_OPEN", to_charlist(tmp)},
          {~c"GPUI_SCREENSHOTS_DIR", to_charlist(baselines)}
        ]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("kill", [to_string(os_pid)], stderr_to_stdout: true)
      await_exit(os_pid, System.monotonic_time(:millisecond) + 10_000)
      File.rm_rf(tmp)
    end)

    wire = connect!(port, endpoint, System.monotonic_time(:millisecond) + @startup_timeout, "")
    %{wire: wire, tmp: tmp, baselines: baselines}
  end

  test "a window's screenshot is kept as a baseline and later runs are compared with it",
       %{wire: wire, tmp: tmp, baselines: baselines} do
    request!(wire, "settle")
    baseline = Path.join(baselines, "form-#{Screenshot.platform()}.png")

    # First run: no baseline, so the capture becomes it and the assertion fails.
    assert {:error, error} = Client.request(wire, "expect", %{"screenshot" => "form"})
    assert error =~ "there was no baseline"
    assert error =~ baseline

    # The capture as the image crate wrote it, decoded here as the native decoder does.
    png = File.read!(baseline)
    assert %{width: width, height: height, pixels: pixels} = PNG.decode!(png)
    assert {:ok, ^width, ^height, ^pixels} = GPUI.Native.Backend.decode_image(png)
    [%{"scale" => scale}] = request!(wire, "windows")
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

  defp request!(wire, command, args \\ %{}) do
    case Client.request(wire, command, args) do
      {:ok, result} -> result
      {:error, reason} -> flunk("#{command} failed: #{reason}")
    end
  end

  # Startup of the app's own VM and native application is OS discovery, bounded by
  # `deadline`; its output is kept for the failure message.
  defp connect!(port, endpoint, deadline, output) do
    receive do
      {^port, {:data, data}} ->
        connect!(port, endpoint, deadline, output <> data)

      {^port, {:exit_status, status}} ->
        flunk("the headless app exited (#{status}):\n#{output}")
    after
      100 ->
        case File.exists?(endpoint) && Client.endpoint(file: endpoint) do
          {:ok, wire} ->
            wire

          _not_yet ->
            if System.monotonic_time(:millisecond) > deadline,
              do: flunk("the headless app didn't start:\n#{output}"),
              else: connect!(port, endpoint, deadline, output)
        end
    end
  end

  defp await_exit(os_pid, deadline) do
    alive? = match?({_, 0}, System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true))

    cond do
      not alive? -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("the headless app didn't exit")
      true -> Process.sleep(50) && await_exit(os_pid, deadline)
    end
  end
end
