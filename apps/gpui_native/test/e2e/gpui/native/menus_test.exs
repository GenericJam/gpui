defmodule GPUI.Native.MenusE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Display.Native
  alias GPUI.Inspector

  @moduletag :e2e

  # Windows and Linux draw the menus as a bar at the top of each window; macOS puts them
  # in the system menu bar.
  @in_window_bar not match?({:unix, :darwin}, :os.type())

  @menus [{"File", [{"Open…", "open", "primary-o"}]}]

  defmodule MenuView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="w-full h-full bg-slate-900 text-white">
        <div id="content" class="w-[160px] h-[40px] bg-slate-700">{assigns.label}</div>
      </div>
      """
    end
  end

  defmodule MenuApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Menus E2E #{System.unique_integer([:positive])}" do
           size(320, 200)
           root(MenuView, label: "Content")
         end
       ]}
    end
  end

  test "a window's menu bar goes away with its menus and with the runtime that set them" do
    first = start_runtime!(:first)
    display = :sys.get_state(first).display
    assert content_top(first) == 0.0

    :ok = Native.set_menus(display, @menus)
    assert content_top(first) > 0.0 == @in_window_bar

    :ok = Native.set_menus(display, [])
    assert content_top(first) == 0.0

    # The menus describe the stopped runtime's commands: a later runtime's windows (the
    # app outlives both) open without them.
    :ok = Native.set_menus(display, @menus)
    :ok = GenServer.stop(first)
    assert content_top(start_runtime!(:second)) == 0.0
  end

  defp start_runtime!(id) do
    {GPUI.Runtime, app: MenuApp, display: Native}
    |> Supervisor.child_spec(id: id, restart: :temporary)
    |> start_supervised!()
  end

  defp content_top(runtime) do
    Inspector.settle(runtime)
    [%{y: y}] = Inspector.find(runtime, test_id: "content")
    y
  end
end
