defmodule GPUI.Native.FileDropE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Transfer

  @moduletag :e2e
  @moduletag timeout: 120_000

  # Attachments dropped from the file manager: the drop zone turns blue while files are
  # over it and lists what was dropped.
  defmodule AttachmentsView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-[420px] h-[320px] gap-3 p-4 bg-[#0f172a] text-white">
        <UI.drop_target
          id="attachments"
          class={zone_class(assigns.over)}
          phx-drag-enter="entered"
          phx-drag-move="moved"
          phx-drag-leave="left"
          phx-drop="dropped"
        >
          <text>Drop files here</text>
        </UI.drop_target>
        <text id="status">{status(assigns)}</text>
        <div id="elsewhere" class="w-[200px] h-[48px] bg-[#334155]"><text>Not a target</text></div>
      </div>
      """
    end

    defp zone_class(true), do: "w-[300px] h-[100px] p-3 bg-[#1d4ed8]"
    defp zone_class(false), do: "w-[300px] h-[100px] p-3 bg-[#1e293b]"

    defp status(assigns) do
      names = Enum.map_join(assigns.dropped, ", ", &Path.basename/1)
      "Over: #{assigns.over}; left: #{assigns.left}; dropped: #{names}"
    end

    @impl GPUI.View
    def handle_event("entered", %{value: %Transfer.Event{}}, assigns),
      do: {:noreply, %{assigns | over: true}}

    def handle_event("moved", %{value: %Transfer.Event{}}, assigns),
      do: {:noreply, %{assigns | moves: assigns.moves + 1}}

    def handle_event("left", %{value: %Transfer.Event{}}, assigns),
      do: {:noreply, %{assigns | over: false, left: assigns.left + 1}}

    def handle_event("dropped", %{value: %Transfer.Event{payload: payload}}, assigns),
      do: {:noreply, %{assigns | over: false, dropped: payload.external_paths}}
  end

  defmodule AttachmentsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(420, 320)
           root(AttachmentsView, over: false, moves: 0, left: 0, dropped: [])
         end
       ]}
    end
  end

  test "files dropped from outside the app reach a drop target as the system delivers them" do
    dir = Path.join(System.tmp_dir!(), "gpui-file-drop-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    File.mkdir_p!(dir)
    # Only the inspector drives it: no desktop driver, which would also subscribe this
    # process to the runtime's updates and so to the events each action reports.
    title = "GPUI File Drop E2E #{System.unique_integer([:positive])}"

    runtime =
      start_supervised!(
        {GPUI.Runtime, app: AttachmentsApp, args: %{title: title}, display: GPUI.Display.Native}
      )

    paths = for name <- ["report.pdf", "photo one.png"], do: touch!(dir, name)

    # The drop target is laid out as one that takes files.
    [zone] = Inspector.find(runtime, test_id: "attachments")
    assert "file_drop" in zone.features
    center = {zone.x + zone.width / 2, zone.y + zone.height / 2}
    assert Inspector.at(runtime, center).handlers["file_drop"] == "attachments"

    # Mid-drag the target is in its drag-over state, as hovered by a file manager's drag.
    hover_mid_drag(runtime, center, paths)

    # Dropped: enter with the paths, moves, the drop with the paths; nothing left over.
    dropped = Inspector.drop_files(runtime, "attachments", paths, steps: 6)
    assert dropped.outcome == "dropped on attachments"
    assert [enter] = of_type(dropped.events, :drag_enter)
    assert %{target_id: "attachments", payload: %{external_paths: ^paths}} = enter.value
    assert of_type(dropped.events, :drag_move) != []
    assert [drop] = of_type(dropped.events, :drop)
    assert %{target_id: "attachments", payload: %{external_paths: ^paths}} = drop.value
    assert of_type(dropped.events, :drag_leave) == []

    assert %{pass: true} =
             Inspector.expect(runtime, "status",
               text: "Over: false; left: 1; dropped: report.pdf, photo one.png"
             )

    # Cancelled: it enters and leaves, and nothing is dropped.
    more = [touch!(dir, "notes.txt")]
    cancelled = Inspector.drop_files(runtime, "attachments", more, cancel: true)

    assert cancelled.outcome ==
             "cancelled: the files left the window without a drop " <>
               "(it was over drop target attachments)"

    assert [%{value: %{payload: %{external_paths: ^more}}}] =
             of_type(cancelled.events, :drag_enter)

    assert [_leave] = of_type(cancelled.events, :drag_leave)
    assert of_type(cancelled.events, :drop) == []
    assert %{pass: true} = Inspector.expect(runtime, "status", text: "left: 2; dropped: report")

    # Dropped somewhere that takes no files: the drop target never hears of it.
    missed = Inspector.drop_files(runtime, "elsewhere", more)
    assert missed.outcome =~ "which is no drop target for files"
    assert transfers(missed.events) == []

    # More paths than a drop target takes: it refuses the drag.
    many = for index <- 1..65, do: touch!(dir, "file-#{index}.txt")
    refused = Inspector.drop_files(runtime, "attachments", many, steps: 2)
    assert refused.outcome =~ "rejected: drop target attachments took no drop"
    assert transfers(refused.events) == []
  end

  # Enters at the window's left edge and moves over the target, holds there, then leaves
  # without dropping: low-level steps, so the state can be looked at in between.
  defp hover_mid_drag(runtime, {x, y} = center, paths) do
    window_id = hd(Inspector.windows(runtime)).id

    :ok =
      GPUI.Runtime.inject_input(runtime, window_id, %{
        kind: "file_enter",
        x: 0,
        y: y,
        paths: paths
      })

    :ok = GPUI.Runtime.inject_input(runtime, window_id, %{kind: "file_move", x: x, y: y})

    assert %{pass: true} = Inspector.expect(runtime, "status", text: "Over: true")

    %{png: png, width: width} =
      Inspector.screenshot(runtime, nil, target: [test_id: "attachments"])

    assert {:ok, ^width, _height, pixels} = GPUI.Native.Backend.decode_image(png)
    # Inside its padding, clear of the text: the drag-over blue.
    <<r, g, b>> = binary_part(pixels, (4 * width + 4) * 4, 3)

    assert Enum.all?(Enum.zip([r, g, b], [0x1D, 0x4E, 0xD8]), fn {got, want} ->
             abs(got - want) <= 2
           end),
           "expected the drag-over blue, got #{inspect({r, g, b})}"

    assert Inspector.at(runtime, center).handlers["file_drop"] == "attachments"

    :ok = GPUI.Runtime.inject_input(runtime, window_id, %{kind: "file_exit", x: 0, y: 0})
    assert %{pass: true} = Inspector.expect(runtime, "status", text: "Over: false; left: 1")
  end

  defp touch!(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, name)
    path
  end

  defp of_type(events, type), do: Enum.filter(events, &(&1[:type] == type))

  defp transfers(events),
    do: Enum.filter(events, &(&1[:type] in [:drag_enter, :drag_move, :drag_leave, :drop]))
end
