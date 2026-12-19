defmodule GPUI.Native.DeepTreeE2ETest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  setup context do
    Desktop.setup(context, [])
  end

  @moduletag :e2e

  defmodule NestedView do
    use GPUI.View

    @impl GPUI.View
    def render(%{depth: depth}) do
      innermost = %GPUI.Element{
        type: :div,
        attrs: [id: "innermost", class: "w-[20px] h-[20px] bg-[#ff0000]"]
      }

      Enum.reduce(1..depth, innermost, fn _level, child ->
        %GPUI.Element{type: :div, children: [child]}
      end)
    end

    @impl GPUI.View
    def handle_info({:depth, depth}, assigns), do: {:noreply, %{assigns | depth: depth}}
  end

  defmodule NestedApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(200, 120)
           root(NestedView, depth: 1)
         end
       ]}
    end
  end

  test "a tree nested 5,000 deep is rejected and logged; the window keeps working",
       %{desktop: desktop} do
    title = "GPUI Deep Tree E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: NestedApp, args: %{title: title})
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows

    log =
      capture_log(fn ->
        assert {:error, {:display_sync_failed, "native_tree_too_deep"}} =
                 GPUI.Runtime.send_view(runtime, window_id, {:depth, 5_000})
      end)

    assert log =~ "GPUI display rejected a view update"
    assert log =~ "native_tree_too_deep"

    assert {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, {:depth, 217})
    assert %{width: width} = Inspector.screenshot(runtime, nil, target: "innermost")
    assert width > 0
  end
end
