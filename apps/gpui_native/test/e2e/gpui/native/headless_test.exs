defmodule GPUI.Native.HeadlessE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.Client
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 240_000

  @project_root Mix.Project.project_file() |> Path.dirname()
  @app Path.join(@project_root, "test/support/desktop/headless_app.exs")
  @umbrella_root Path.expand("../..", @project_root)
  @startup_timeout 120_000

  # Headless mode is per OS process, so the app runs in its own (`mix run`, this MIX_ENV,
  # already compiled) and is driven over its inspector endpoint.
  setup context do
    id = System.unique_integer([:positive])
    title = "GPUI Headless E2E #{id}"
    endpoint = Path.join(System.tmp_dir!(), "gpui-headless-#{id}.json")
    opener = opener!(id)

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
          {~c"GPUI_HEADLESS_E2E_TITLE", to_charlist(title)},
          {~c"GPUI_HEADLESS_E2E_OPEN", to_charlist(opener.target)},
          {~c"PATH", to_charlist(opener.bin <> ":" <> System.get_env("PATH"))}
        ]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    # Gone before the next test starts: its windows closing mid-way through another test's
    # window lookup make that lookup fail (X11 BadWindow).
    on_exit(fn ->
      System.cmd("kill", [to_string(os_pid)], stderr_to_stdout: true)
      await_exit(os_pid, System.monotonic_time(:millisecond) + 10_000)
      File.rm(endpoint)
      File.rm_rf(opener.dir)
    end)

    wire = connect!(port, endpoint, System.monotonic_time(:millisecond) + @startup_timeout, "")
    {:ok, desktop: desktop} = Desktop.setup(context, [])
    %{wire: wire, title: title, desktop: desktop, opener: opener}
  end

  # Whatever a URL or path handed to the system would run, logging to `log`: `xdg-open`
  # (Linux URLs, files and, without a portal, reveals) and `open` (macOS files) first on
  # the app's PATH, and `target`, an app bundle macOS launches when a URL or open names it.
  defp opener!(id) do
    dir = Path.join(System.tmp_dir!(), "gpui-headless-open-#{id}")
    bin = Path.join(dir, "bin")
    target = Path.join(dir, "Opener.app")
    log = Path.join(dir, "opened.log")
    script = ~s(#!/bin/sh\necho "$0 $*" >> "#{log}"\n)

    for path <- [Path.join(bin, "xdg-open"), Path.join(bin, "open"), executable(target)] do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, script)
      File.chmod!(path, 0o755)
    end

    File.write!(Path.join(target, "Contents/Info.plist"), """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>opener</string>
    <key>CFBundleIdentifier</key><string>dev.gpui.headless-e2e.opener-#{id}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSUIElement</key><true/>
    </dict></plist>
    """)

    %{dir: dir, bin: bin, target: target, log: log}
  end

  defp executable(app), do: Path.join(app, "Contents/MacOS/opener")

  defmodule DecoyView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div id="decoy" class="flex w-full h-full bg-[#14532d] text-white" phx-click="clicked">
        <text>Decoy: {assigns.clicks}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("clicked", _event, assigns),
      do: {:noreply, %{assigns | clicks: assigns.clicks + 1}}
  end

  defmodule DecoyApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(420, 360)
           root(DecoyView, clicks: 0)
         end
       ]}
    end
  end

  test "a headless app is driven through its inspector while its window is never on screen",
       %{wire: wire, title: title, desktop: desktop, opener: opener} do
    assert %{"headless" => true, "screenshot" => true} = request!(wire, "capabilities")
    request!(wire, "settle")

    # Activated as a shown window would be, without the system's involvement.
    assert [%{"title" => ^title, "focused" => true, "platform" => platform} = window] =
             request!(wire, "windows")

    # What the app hands to the system is recorded for the agent and opens nothing.
    for name <- ["Help", "Open", "Show"],
        do: request!(wire, "click", %{"target" => %{"role" => "button", "name" => name}})

    target = opener.target

    opened = [
      %{"kind" => "url", "target" => "file://" <> URI.encode(target)},
      %{"kind" => "path", "target" => target},
      %{"kind" => "reveal", "target" => target}
    ]

    assert %{"opened" => ^opened} = request!(wire, "opened")
    assert %{"opened" => ^opened} = request!(wire, "opened", %{"clear" => true})
    assert %{"opened" => []} = request!(wire, "opened")

    title_box = %{"role" => "textbox", "name" => "Title"}

    assert %{"value" => "Invoice 7"} =
             request!(wire, "fill", %{"target" => title_box, "text" => "Invoice 7"})

    assert %{"pass" => true} = request!(wire, "expect", %{"target" => "title", "focused" => true})

    assert %{"checked" => true} = request!(wire, "check", %{"target" => "copy"})

    assert %{"effect" => %{"verdict" => "changed state"}} =
             request!(wire, "click", %{"target" => %{"role" => "button", "name" => "Count"}})

    request!(wire, "drag", %{"from" => "card", "to" => "bin"})

    assert %{"pass" => true} =
             request!(wire, "expect", %{"target" => "status", "text" => "Count: 1; Dropped: card"})

    # Screenshots render the window's frame offscreen: the card is red, the page around it not.
    assert %{"png" => png, "width" => width, "height" => height} =
             request!(wire, "screenshot", %{"target" => "card"})

    assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(Base.decode64!(png))
    assert_color(pixels, width, {width / 2, height / 2}, {255, 0, 0})

    # The whole window: the bin's right end (left of it is its label) where layout puts it.
    assert [%{"x" => x, "y" => y, "width" => w, "height" => h}] =
             request!(wire, "find", %{"query" => %{"test_id" => "bin"}})

    assert %{"png" => png, "width" => width, "height" => height} = request!(wire, "screenshot")
    assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(Base.decode64!(png))
    scale = window["scale"]
    assert_color(pixels, width, {(x + w - 6) * scale, (y + h / 2) * scale}, {0x33, 0x41, 0x55})

    # Activating brings nothing forward.
    assert %{"activated" => true} = request!(wire, "activate")

    # Wayland has no global window list or synthetic input to look with.
    if platform != "wayland",
      do:
        assert_unreachable_by_the_system(
          wire,
          desktop,
          window,
          request!(wire, "eval", %{"code" => "System.pid()"})
        )

    assert_nothing_opened(wire, opener)
  end

  # The opens above were handed nowhere: seconds later nothing has run. Not vacuous: the
  # app finds the logging stand-ins first on its PATH, and on macOS the system launches
  # the target bundle when asked.
  defp assert_nothing_opened(wire, opener) do
    assert {:error, :enoent} = File.read(opener.log)

    for name <- ["xdg-open", "open"] do
      code = ~s|System.find_executable("#{name}")|
      expected = inspect(Path.join(opener.bin, name))
      assert %{"result" => ^expected} = request!(wire, "eval", %{"code" => code})
    end

    if match?({:unix, :darwin}, :os.type()) do
      # In the background (-g): activating it would leave the terminal, not this VM, in
      # front afterwards, covering later tests' windows.
      {_, 0} = System.cmd("open", ["-g", opener.target])
      assert await_file(opener.log, System.monotonic_time(:millisecond) + 10_000)
      # Only this launch: none of the app's.
      assert [launch] = String.split(File.read!(opener.log), "\n", trim: true)
      assert String.ends_with?(launch, "Opener.app/Contents/MacOS/opener ")
    end
  end

  # Discovery of a process the system launches, bounded by `deadline`.
  defp await_file(path, deadline) do
    cond do
      File.exists?(path) -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(50) && await_file(path, deadline)
    end
  end

  # The window is not on screen, the app is not active, and the system's mouse and
  # keyboard at the window's place reach the visible window there instead.
  defp assert_unreachable_by_the_system(wire, desktop, window, %{"result" => pid}) do
    os_pid = String.trim(pid, "\"")
    title = window["title"]

    assert %{window: :off_screen, app_active: active} =
             Desktop.window_presence!(desktop, os_pid, title)

    refute active

    decoy_title = "GPUI Headless Decoy E2E #{System.unique_integer([:positive])}"
    decoy = start_runtime!(desktop, app: DecoyApp, args: %{title: decoy_title})
    Inspector.settle(decoy)
    decoy_window = Desktop.window!(desktop, decoy_title)
    info = Desktop.window_info!(desktop, decoy_window)

    # Both windows are the same size, centered on the same display: the click lands where
    # the headless window is.
    content = Map.get(info, :content_frame, info.frame)
    point = {content.width / 2, content.height / 2}
    global = {content.x + content.width / 2, content.y + content.height / 2}

    assert inside?(global, window["screen"]),
           "#{inspect(global)} is not over #{inspect(window["screen"])}"

    Desktop.click!(desktop, decoy_window, at: point)
    assert %{pass: true} = Inspector.expect(decoy, nil, assigns: [:clicks], equals: 1)
    Desktop.type!(desktop, decoy_window, "zz")
    Inspector.settle(decoy)
    request!(wire, "settle")

    assert %{"count" => 1, "title" => "Invoice 7"} = request!(wire, "assigns")

    assert %{window: :off_screen, app_active: active} =
             Desktop.window_presence!(desktop, os_pid, title)

    refute active
  end

  defp inside?({x, y}, %{"x" => left, "y" => top, "width" => width, "height" => height}),
    do: x > left and x < left + width and y > top and y < top + height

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

  defp assert_color(pixels, width, {x, y}, {r, g, b}) do
    offset = (trunc(y) * width + trunc(x)) * 4
    <<pr, pg, pb>> = binary_part(pixels, offset, 3)

    assert Enum.all?(Enum.zip([pr, pg, pb], [r, g, b]), fn {got, want} -> abs(got - want) <= 2 end),
           "expected #{inspect({r, g, b})} at #{inspect({x, y})}, got #{inspect({pr, pg, pb})}"
  end
end
