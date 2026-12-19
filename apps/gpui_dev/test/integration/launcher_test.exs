defmodule GPUI.DevServer.LauncherTest do
  use GPUI.TestSupport.DevServer.Case, async: false

  alias GPUI.DevServer.{Apps, Launcher, Tools}
  alias GPUI.Inspector.Client

  @fake_app Path.expand("../support/fake_app.exs", __DIR__)

  setup do
    Phoenix.PubSub.subscribe(GPUI.DevServer.PubSub, "apps")
    :ok
  end

  # The launched process's output arrives asynchronously; each chunk is announced.
  defp await_line(handle, line, since \\ 0) do
    {:ok, %{lines: lines}} = Launcher.output(handle, since, 10_000)

    unless line in lines do
      assert_receive {:app, _what, ^handle}, 10_000
      await_line(handle, line, since)
    end
  end

  defp pgid(os_pid) do
    {out, 0} = System.cmd("ps", ["-o", "pgid=", "-p", to_string(os_pid)])
    String.trim(out)
  end

  defp launch!(spec) do
    assert {:ok, info} = Launcher.launch(Map.put_new(spec, "timeout", 30_000))
    on_exit(fn -> File.rm(info.endpoint_file) end)
    info
  end

  test "launches an app with inspection on, drives it, and stops it" do
    info = launch!(%{"command" => "elixir #{@fake_app}", "name" => "fake"})

    assert info.handle == "fake"
    assert info.status == :running
    assert info.app == "FakeLaunchedApp"

    assert {:ok, endpoint} = Apps.endpoint("fake")
    assert {:ok, %{"hello" => "there"}} = Client.request(endpoint, "echo", %{"hello" => "there"})
    assert Enum.any?(Apps.list(), &(&1.handle == "fake" and &1.launched))

    await_line("fake", "fake app ready")

    assert {:ok, %{status: :stopped}} = Launcher.stop("fake")
    assert {:ok, %{lines: lines}} = Launcher.output("fake")
    assert "fake app stopping" in lines
    refute File.exists?(info.endpoint_file)
    assert {:error, message} = Apps.endpoint("fake")
    assert message =~ "stopped"
  end

  # A `kill` that records what it is asked and refuses what could reach beyond the app it
  # was meant for: a negative operand before `--` (Ubuntu 24.04's procps 4.0.4 reads
  # `-TERM -1443247` as kill(-1), every process the user owns: on CI the runner itself),
  # or this VM's own group.
  defp recording_kill(dir) do
    log = Path.join(dir, "kill.log")
    shim = Path.join(dir, "kill")

    File.write!(shim, """
    #!/bin/sh
    log="${0%/*}/kill.log"
    printf '%s\\n' "$*" >> "$log"
    after=
    for arg in "$@"; do
      case "$arg" in
        --) after=1 ;;
        -#{pgid(System.pid())}) echo refused >> "$log"; exit 1 ;;
        -[0-9]*) [ -n "$after" ] || { echo refused >> "$log"; exit 1; } ;;
      esac
    done
    exec #{System.find_executable("kill")} "$@"
    """)

    File.chmod!(shim, 0o755)
    {dir, log}
  end

  defp calls(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  # Puts `recording_kill/1` first on this VM's PATH for the rest of the test; its log.
  defp record_kills_in_this_vm(dir) do
    {bin, log} = recording_kill(dir)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)
    log
  end

  # A signal an app sends to its process group (or that its group gets) must not reach the
  # server: launched apps run in their own session, and the app signals only that group.
  # Were either not so, this SIGTERM would stop the test VM itself (on CI, the runner too).
  @tag :tmp_dir
  @tag skip: match?({:win32, _}, :os.type()) && "process groups are Unix-only"
  test "stopping an app never signals the server, even when the app signals its own group",
       %{tmp_dir: tmp} do
    {bin, log} = recording_kill(tmp)

    info =
      launch!(%{
        "command" => "elixir #{@fake_app}",
        "name" => "group",
        "env" => %{
          "FAKE_APP_SIGNAL_GROUP" => "1",
          "PATH" => bin <> ":" <> System.get_env("PATH")
        }
      })

    app_group = pgid(info.os_pid)
    refute app_group == pgid(System.pid())
    assert {:ok, %{status: :stopped}} = Launcher.stop("group")
    assert {:ok, %{lines: lines}} = Launcher.output("group")
    assert "fake app stopping" in lines
    assert calls(log) == ["-s TERM -- -#{app_group}"]
  end

  test "host tools act on the most recent live app when no app is given" do
    assert {:error, "no app has been launched" <> _} = Tools.call("output", %{})

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "older"})
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "newer"})
    await_line("newer", "fake app ready")

    assert {:ok, [%{"text" => text}]} = Tools.call("stop", %{})
    assert %{"handle" => "newer", "status" => "stopped"} = JSON.decode!(text)

    # The newest one stopped, so the default is the newest app still running.
    assert {:ok, [%{"text" => text}]} = Tools.call("stop", %{})
    assert %{"handle" => "older", "status" => "stopped"} = JSON.decode!(text)

    # Nothing runs any more: the default is the newest app, whatever its state.
    assert {:ok, [%{"text" => text}]} = Tools.call("output", %{})
    assert "fake app ready" in JSON.decode!(text)["lines"]
    assert {:ok, %{lines: lines}} = Launcher.output("newer")
    assert JSON.decode!(text)["lines"] == lines
  end

  test "restart runs the same command again" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "again"})
    {:ok, %{next: mark}} = Launcher.output("again")

    assert {:ok, %{status: :running}} = Launcher.restart("again", 30_000)
    await_line("again", "fake app booting", mark)
    assert {:ok, %{lines: lines}} = Launcher.output("again", mark)
    assert Enum.any?(lines, &(&1 =~ "restarting"))

    Launcher.stop("again")
  end

  test "headless runs the app with GPUI_HEADLESS=1, and restart keeps it" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "hidden", "headless" => true})
    assert {:ok, endpoint} = Apps.endpoint("hidden")

    assert {:ok, %{"value" => "1"}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_HEADLESS"})

    assert {:ok, %{status: :running}} = Launcher.restart("hidden", 30_000)
    assert {:ok, endpoint} = Apps.endpoint("hidden")

    assert {:ok, %{"value" => "1"}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_HEADLESS"})

    Launcher.stop("hidden")

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "shown"})
    assert {:ok, endpoint} = Apps.endpoint("shown")

    assert {:ok, %{"value" => nil}} =
             Client.request(endpoint, "getenv", %{"name" => "GPUI_HEADLESS"})

    Launcher.stop("shown")

    assert {:error, "headless must be true or false"} =
             Launcher.launch(%{"command" => "elixir #{@fake_app}", "headless" => "yes"})
  end

  test "default handles count up" do
    a = launch!(%{"command" => "elixir #{@fake_app}"})
    b = launch!(%{"command" => "elixir #{@fake_app}"})
    assert a.handle != b.handle
    assert a.handle =~ ~r/^app-\d+$/
    Launcher.stop(a.handle)
    Launcher.stop(b.handle)
  end

  test "an app that exits before it can be driven reports its output" do
    command = ["elixir", "-e", "IO.puts(\"boom: missing config\"); System.halt(3)"]

    assert {:error, message} = Launcher.launch(%{"command" => command, "timeout" => 30_000})
    assert message =~ "exited with status 3"
    assert message =~ "boom: missing config"
  end

  # An app that allows one instance hands off to the running copy and exits.
  test "a launch that exits while a copy of the app runs names that copy" do
    running = launch!(%{"command" => "elixir #{@fake_app}", "name" => "running-copy"})

    assert {:error, message} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", "System.halt"],
               "name" => "handed-off",
               "timeout" => 30_000
             })

    assert message =~
             "endpoint #{running.endpoint_file} belongs to pid #{running.os_pid} " <>
               "(FakeLaunchedApp), which is still running"

    assert {:ok, %{handoff: %{os_pid: os_pid}}} = Launcher.info("handed-off")
    assert to_string(os_pid) == to_string(running.os_pid)
    assert {:error, reason} = Apps.endpoint("handed-off")
    assert reason =~ "belongs to pid #{running.os_pid}"
    Launcher.stop("running-copy")
  end

  test "a launch that crashes while a copy of the app runs is reported as a crash" do
    running = launch!(%{"command" => "elixir #{@fake_app}", "name" => "running-copy"})

    assert {:error, message} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", "System.halt(3)"],
               "name" => "crashed",
               "timeout" => 30_000
             })

    assert message =~ "crashed exited with status 3"
    refute message =~ "belongs to pid #{running.os_pid}"
    assert {:ok, %{handoff: nil}} = Launcher.info("crashed")
    Launcher.stop("running-copy")
  end

  # Killed by pid, never as a group: an exited app's group id could already belong to an
  # unrelated group. On Unix the kills go through `recording_kill/1`.
  @tag :tmp_dir
  test "an app that never opens an endpoint is killed on stop, by its pid alone", %{
    tmp_dir: tmp
  } do
    command = ["elixir", "-e", "IO.puts(\"compiling\"); Process.sleep(:infinity)"]

    assert {:ok, %{status: :starting, handle: handle, os_pid: os_pid}} =
             Launcher.launch(%{"command" => command, "timeout" => 500})

    unix? = not match?({:win32, _}, :os.type())
    log = if unix?, do: record_kills_in_this_vm(tmp)

    assert {:ok, %{status: :stopped}} = Launcher.stop(handle)
    if unix?, do: assert(calls(log) == ["-s KILL -- #{os_pid}"])
  end

  test "output pages forward from a mark" do
    script = "for i <- 1..5, do: IO.puts(\"line \#{i}\"); Process.sleep(:infinity)"

    {:ok, %{handle: handle}} =
      Launcher.launch(%{"command" => ["elixir", "-e", script], "timeout" => 0})

    await_line(handle, "line 5")

    assert {:ok, %{lines: ["line 1", "line 2"], next: next}} = Launcher.output(handle, 0, 2)
    assert {:ok, %{lines: ["line 3", "line 4", "line 5"]}} = Launcher.output(handle, next, 10)
    Launcher.stop(handle)
  end

  test "bad launch specs are errors" do
    assert {:error, "command not found: no-such-gpui-command"} =
             Launcher.launch(%{"command" => "no-such-gpui-command"})

    assert {:error, "no such directory: " <> _} =
             Launcher.launch(%{"command" => "elixir", "cwd" => "/no/such/dir"})

    assert {:error, _} = Launcher.stop("never-launched")
  end
end
