defmodule GPUI.Native.KeyRepeatE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  defmodule PagesView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex w-full h-full p-4 bg-slate-900 text-white">Pages</div>
      """
    end

    @impl GPUI.View
    def handle_event(event, payload, assigns) do
      send(assigns.test, {:command, event, Map.get(payload, :value)})
      {:noreply, assigns}
    end
  end

  defmodule PagesApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title, test: test}) do
      {:ok,
       [
         window title do
           size(320, 140)
           shortcut("scan", "space")
           shortcut("next_page", "right")
           root(PagesView, test: test)
         end
       ]}
    end
  end

  defmodule TwoWindowsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title, test: test}) do
      {:ok,
       [
         window "first", title <> " first" do
           size(320, 140)
           shortcut("next_page", "right")
           shortcut("close", "escape")
           root(PagesView, test: test)
         end,
         window "second", title <> " second" do
           size(320, 140)
           shortcut("dismiss", "escape")
           root(PagesView, test: test)
         end
       ]}
    end
  end

  # The X server's own auto-repeat of a key held down (XTest), not simulated repeats: X11
  # reported every repeat as a new press, so a held Space scanned once per repeat.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 key auto-repeat"
  test "a key held down on X11 repeats as held key downs: once per press, or flagged",
       %{desktop: desktop} do
    title = "GPUI Key Repeat E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: PagesApp, args: %{title: title, test: self()})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    # Past the X server's repeat delay (660 ms by default), with repeats every 40 ms.
    Desktop.hold_key!(desktop, window, "Right", 1_500)
    assert_receive {:command, "next_page", nil}, 3_000
    assert_receive {:command, "next_page", %{repeat: true}}, 3_000

    Desktop.hold_key!(desktop, window, "space", 1_500)
    assert_receive {:command, "scan", nil}, 3_000
    flush_next_pages()
    refute_receive {:command, "scan", _value}, 500
  end

  # A release and a second press of the same key less than 20 ms apart, read in one go
  # (XTest, no delay between them). Upstream dropped such a release as the X server's
  # auto-repeat; with detectable auto-repeat every release is real, and dropping it made
  # the second press a held key that ran no once-per-press command.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 key events"
  test "a quick second press of a key is a press of its own", %{desktop: desktop} do
    title = "GPUI Key Repeat E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: PagesApp, args: %{title: title, test: self()})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)
    Desktop.focus!(desktop, window)

    Desktop.keys!(desktop, down: "space", up: "space", down: "space", up: "space")
    assert_receive {:command, "scan", nil}, 3_000
    assert_receive {:command, "scan", nil}, 3_000
  end

  # Two releases read in one go, one after the other: the first was dropped, so its key
  # stayed held and its next press ran no once-per-press command.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 key events"
  test "back-to-back releases both release their keys", %{desktop: desktop} do
    title = "GPUI Key Repeat E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: PagesApp, args: %{title: title, test: self()})
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)
    Desktop.focus!(desktop, window)

    Desktop.keys!(desktop, down: "Right", down: "space", up: "space", up: "Right")
    assert_receive {:command, "next_page", nil}, 3_000
    assert_receive {:command, "scan", nil}, 3_000

    Desktop.keys!(desktop, down: "space", up: "space")
    assert_receive {:command, "scan", nil}, 3_000
  end

  # Focus leaving and coming back while the key stays down: the window heard no release,
  # so the key is still held, and its next repeat is a repeat, not a new press.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 key auto-repeat"
  test "a key held across a focus change keeps repeating as held", %{desktop: desktop} do
    %{first: first, second: second} = start_two_windows!(desktop)
    Desktop.focus!(desktop, first)

    Desktop.keys!(desktop, down: "Right")

    try do
      assert_receive {:command, "next_page", nil}, 3_000
      Desktop.focus!(desktop, second)
      Desktop.focus!(desktop, first)
      # Past the X server's repeat delay (660 ms by default), repeats in the first window.
      Process.sleep(1_500)
    after
      Desktop.keys!(desktop, up: "Right")
    end

    assert_receive {:command, "next_page", %{repeat: true}}, 3_000
    refute_receive {:command, "next_page", nil}, 500
  end

  # A shortcut closes its window while its key is down; the key comes up with no window
  # of the app focused, so the app never hears that release. The next press, in the
  # other window, is a press.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11 key events"
  test "a key down as its window closes is up for the next window", %{desktop: desktop} do
    %{runtime: runtime, first: first, second: second} = start_two_windows!(desktop)
    Desktop.park_pointer!(desktop)
    Desktop.focus!(desktop, first)

    Desktop.keys!(desktop, down: "Escape")

    try do
      assert_receive {:command, "close", nil}, 3_000
      assert {:ok, _snapshot} = GPUI.Runtime.close_window(runtime, "first")
    after
      Desktop.keys!(desktop, up: "Escape")
    end

    Desktop.focus!(desktop, second)
    Desktop.keys!(desktop, down: "Escape", up: "Escape")
    assert_receive {:command, "dismiss", nil}, 3_000
  end

  defp start_two_windows!(desktop) do
    title = "GPUI Key Repeat E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: TwoWindowsApp, args: %{title: title, test: self()})

    ids = Map.new(GPUI.Inspector.windows(runtime), &{&1.title, &1.id})

    for name <- [:first, :second], into: %{runtime: runtime} do
      window_title = "#{title} #{name}"
      window = Desktop.window!(desktop, window_title)
      Desktop.await_frame!(desktop, runtime, Map.fetch!(ids, window_title), window)
      {name, window}
    end
  end

  defp flush_next_pages do
    receive do
      {:command, "next_page", _value} -> flush_next_pages()
    after
      0 -> :ok
    end
  end
end
