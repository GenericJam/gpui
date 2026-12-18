defmodule GPUI.Test.Native.LiveRegionTest do
  use GPUI.Test, native: [size: {320, 120}]

  defmodule StatusView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col gap-2">
        <div id="status" accessibility_role="status" accessibility_live="polite">{assigns.status}</div>
        <div id="saves">{"Saves: #{assigns.saves}"}</div>
      </div>
      """
    end
  end

  test "a live region's new text is the name screen readers announce", %{ui: ui} do
    render(ui, StatusView, status: "", saves: 0)
    assert %{role: "status", live: "polite"} = empty = accessible(ui, "status")
    refute Map.has_key?(empty, :name)

    # The text is the region's value too: macOS announces a live region's value, Windows
    # and Linux its name.
    render(ui, StatusView, status: "Saved", saves: 1)

    assert aria_snapshot(ui, within: "status") ==
             ~s(- status "Saved" #status [live=polite]: Saved\n)

    # A re-render that leaves the region's text alone leaves its name alone: nothing new
    # to announce.
    render(ui, StatusView, status: "Saved", saves: 2)
    assert %{name: "Saved", live: "polite"} = accessible(ui, role: :status)
  end
end
