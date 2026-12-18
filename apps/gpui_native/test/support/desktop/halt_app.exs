# The app GPUI.Native.HaltE2ETest halts: it opens a native window, redraws it continuously,
# prints "halting" and, while GPUI is still drawing, ends the VM as GPUI_HALT_E2E says:
# `halt` (System.halt(3)), `stop` (System.stop(4)), `end` (the script returns and
# `mix run` halts with 0, as `mix test` does when its tests are done) or `halt_unflushed`
# (`:erlang.halt(5, flush: false)`).

alias GPUI.Display.Native

{:ok, display} = Native.start_link([])

window = fn frame ->
  %{
    id: 1,
    title: "GPUI Halt E2E",
    size: [320, 200],
    min_size: nil,
    resizable: true,
    chrome: :system,
    lifecycle: [],
    commands: [],
    release_focus: true,
    root: %{
      tree: %{
        type: :div,
        attrs: %{},
        children: [%{type: :text, attrs: %{}, children: ["Frame #{frame}"]}]
      }
    }
  }
end

# Each sync changes the window's text, so every one is drawn again, until GPUI stops.
draw = fn draw, frame ->
  case Native.sync(display, %GPUI.Snapshot{windows: [window.(frame)], resources: %{}}) do
    :ok -> draw.(draw, frame + 1)
    {:error, _reason} -> :ok
  end
end

:ok = Native.sync(display, %GPUI.Snapshot{windows: [window.(0)], resources: %{}})
spawn_link(fn -> draw.(draw, 1) end)
Process.sleep(500)

IO.puts("halting")

case System.fetch_env!("GPUI_HALT_E2E") do
  "halt" ->
    System.halt(3)

  "stop" ->
    System.stop(4)
    # System.stop/1 returns at once; the VM stops around this process.
    Process.sleep(:infinity)

  "end" ->
    :ok

  "halt_unflushed" ->
    :erlang.halt(5, flush: false)
end
