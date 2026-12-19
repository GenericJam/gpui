defmodule GPUI.Native.FocusEventsE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop
  alias GPUI.TestSupport.Desktop.Linux

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # A text input reporting its focus changes to the test.
  defmodule FieldView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-slate-900 text-white">
        <UI.input
          id={assigns.field}
          label="Name"
          value={assigns.name}
          phx-change="changed"
          phx-focus="focused"
          phx-blur="blurred"
        />
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("changed", %{value: name}, assigns), do: {:noreply, %{assigns | name: name}}

    def handle_event(event, _payload, assigns) do
      send(assigns.test, {event, assigns.field})
      {:noreply, assigns}
    end
  end

  defmodule FieldsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title, test: test}) do
      {:ok,
       [
         window "first", title <> " first" do
           size(320, 140)
           root(FieldView, test: test, field: "first-name", name: "")
         end,
         window "second", title <> " second" do
           size(320, 140)
           root(FieldView, test: test, field: "second-name", name: "")
         end
       ]}
    end
  end

  test "activate makes a window active, and its element focus changes reach the view",
       %{desktop: desktop} do
    %{runtime: runtime, first: first, second: second} = start_fields!(desktop)

    # A newly opened window is active, as a window manager makes it, also with none (Xvfb):
    # the second, opened last, has the focus without an `activate`.
    if match?({:unix, :linux}, :os.type()),
      do: assert(await_focused(runtime, second) == %{first => false, second => true})

    Inspector.activate(runtime, window: first)
    assert focused(runtime) == %{first => true, second => false}

    Inspector.click(runtime, "first-name", window: first)
    assert_receive {"focused", "first-name"}

    # Another window becoming active blurs the focused element, as on a desktop, and
    # coming back focuses it again.
    Inspector.activate(runtime, window: second)
    assert focused(runtime) == %{first => false, second => true}
    assert_receive {"blurred", "first-name"}

    Inspector.activate(runtime, window: first)
    assert_receive {"focused", "first-name"}

    Inspector.blur(runtime, window: first)
    assert_receive {"blurred", "first-name"}
    refute_received {"focused", "second-name"}
  end

  # A window manager that crashed leaves its EWMH properties on the root window: it listed
  # _NET_ACTIVE_WINDOW, and its supporting window is gone. None runs, so the app gives its
  # windows the focus itself.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 window managers"
  test "a dead window manager's properties don't keep the focus from the windows",
       %{desktop: desktop} do
    Linux.stale_window_manager!()
    on_exit(&Linux.clear_window_manager!/0)
    %{runtime: runtime, first: first, second: second} = start_fields!(desktop)

    assert await_focused(runtime, second) == %{first => false, second => true}
    Inspector.activate(runtime, window: first)
    assert focused(runtime) == %{first => true, second => false}
  end

  # A window manager without EWMH (as twm) runs: the focus is its to give. The app asks it
  # to activate a window (_NET_ACTIVE_WINDOW) rather than take the focus itself; this one
  # leaves the request unanswered.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 window managers"
  test "with a window manager running, the focus is the window manager's",
       %{desktop: desktop} do
    start_supervised!({Linux.WindowManager, owner: self()})
    # Off the windows: the X server would focus the window under the pointer.
    Desktop.park_pointer!(desktop)
    %{runtime: runtime, title: title, first: first, second: second} = start_fields!(desktop)
    %Desktop.Window{id: x_first} = Desktop.window!(desktop, title <> " first")

    Inspector.activate(runtime, window: first)
    assert_receive {:window_manager, :activate, ^x_first}, 3_000
    assert focused(runtime) == %{first => false, second => false}
  end

  defp start_fields!(desktop) do
    title = "GPUI Focus Events E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: FieldsApp, args: %{title: title, test: self()})

    %{
      runtime: runtime,
      title: title,
      first: window_id!(runtime, title <> " first"),
      second: window_id!(runtime, title <> " second")
    }
  end

  defp window_id!(runtime, title) do
    %{id: id} = Enum.find(Inspector.windows(runtime), &(&1.title == title))
    id
  end

  # The window manager (or the X server) reports focus asynchronously: bounded discovery.
  defp await_focused(runtime, window, attempts \\ 40) do
    state = focused(runtime)

    if state[window] or attempts == 0 do
      state
    else
      Process.sleep(50)
      await_focused(runtime, window, attempts - 1)
    end
  end

  defp focused(runtime), do: Map.new(Inspector.windows(runtime), &{&1.id, &1.focused})
end
