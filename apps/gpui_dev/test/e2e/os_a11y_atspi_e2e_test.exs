defmodule GPUI.DevServer.OSA11yATSPIE2ETest do
  # The controlled-form example's AT-SPI tree on Linux, read over its inspector endpoint
  # (`os_a11y`) and compared with aria_snapshot.
  #
  # Starts its own private session bus (with `GSETTINGS_BACKEND=memory` and isolated XDG
  # directories so host dconf is never touched) and a plain `dbus-daemon` accessibility bus
  # with `at-spi2-registryd`, because `at-spi-bus-launcher`'s dbus-broker mode needs
  # systemd and fails inside `dbus-run-session`.
  use ExUnit.Case, async: false

  alias GPUI.DevServer.{Apps, Launcher}
  alias GPUI.Inspector.Client

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag timeout: 900_000

  @accessibility_conf "/usr/share/defaults/at-spi2/accessibility.conf"
  @registryd_paths [
    "/usr/libexec/at-spi2-registryd",
    "/usr/lib/at-spi2-core/at-spi2-registryd"
  ]

  @skip_reason (cond do
                  not match?({:unix, :linux}, :os.type()) ->
                    "AT-SPI: Linux only"

                  is_nil(System.find_executable("dbus-daemon")) ->
                    "AT-SPI E2E requires dbus-daemon"

                  is_nil(System.find_executable("dbus-send")) ->
                    "AT-SPI E2E requires dbus-send"

                  not File.exists?(@accessibility_conf) ->
                    "AT-SPI E2E requires #{@accessibility_conf}"

                  is_nil(
                    System.find_executable("at-spi2-registryd") ||
                        Enum.find(@registryd_paths, &File.exists?/1)
                  ) ->
                    "AT-SPI E2E requires at-spi2-registryd"

                  true ->
                    false
                end)

  @moduletag skip: @skip_reason

  @root Path.expand("../../../..", __DIR__)
  @command "mix run --no-halt apps/gpui/examples/getting_started/04_controlled_form.exs"

  # Plain `<text>` currently has no AccessKit node (#102, fixed on a separate unmerged
  # branch), so the heading, field label and status line are expected to show as missing.
  # The text box keeps "Display name" as its name.
  @unexposed ["Profile", "Display name (required)", "Saved"]

  setup do
    start_supervised!({Phoenix.PubSub, name: GPUI.DevServer.PubSub})
    start_supervised!(Launcher)
    :ok
  end

  defp registryd_path do
    System.find_executable("at-spi2-registryd") || Enum.find(@registryd_paths, &File.exists?/1)
  end

  defp start_daemon!(args, env, runtime_dir) do
    dbus_daemon = System.find_executable("dbus-daemon")

    port =
      Port.open({:spawn_executable, dbus_daemon}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, args},
        {:env, Enum.map(env, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)},
        {:line, 4096}
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> stop_os_pid(os_pid, runtime_dir) end)
    address = read_address!(port, "")
    {port, os_pid, address}
  end

  defp read_address!(port, buffer) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        trimmed = String.trim(line)

        if String.starts_with?(trimmed, "unix:") do
          trimmed
        else
          read_address!(port, buffer <> line <> "\n")
        end

      {^port, {:data, {:noeol, chunk}}} ->
        read_address!(port, buffer <> chunk)

      {^port, {:exit_status, status}} ->
        flunk("dbus-daemon exited with #{status}: #{buffer}")
    after
      5_000 ->
        flunk("timed out waiting for dbus-daemon address: #{buffer}")
    end
  end

  defp stop_os_process(port, os_pid, runtime_dir) do
    if Port.info(port) != nil, do: Port.close(port)
    stop_os_pid(os_pid, runtime_dir)
  end

  defp stop_os_pid(os_pid, runtime_dir) do
    if running_for_run?(os_pid, runtime_dir) do
      System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)
      wait_for_exit(os_pid, runtime_dir, 20)
    end

    :ok
  end

  defp wait_for_exit(os_pid, runtime_dir, 0) do
    if running_for_run?(os_pid, runtime_dir) do
      System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end

    :ok
  end

  defp wait_for_exit(os_pid, runtime_dir, attempts) do
    if running_for_run?(os_pid, runtime_dir) do
      Process.sleep(50)
      wait_for_exit(os_pid, runtime_dir, attempts - 1)
    else
      :ok
    end
  end

  # Guard against ever signalling a reused PID or a user session daemon: only signal
  # live (non-zombie) processes carrying this test's isolated XDG_RUNTIME_DIR.
  defp running_for_run?(os_pid, runtime_dir) do
    marker = "XDG_RUNTIME_DIR=#{runtime_dir}"

    with {:ok, stat} <- File.read("/proc/#{os_pid}/stat"),
         [_, rest] <- String.split(stat, ") ", parts: 2),
         false <- String.starts_with?(rest, ["Z ", "X "]),
         {:ok, environ} <- File.read("/proc/#{os_pid}/environ") do
      marker in String.split(environ, <<0>>, trim: true)
    else
      _ -> false
    end
  end

  defp with_atspi_bus(fun) do
    tmp = Path.join(System.tmp_dir!(), "gpui-atspi-e2e-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp) end)

    runtime_dir = Path.join(tmp, "run")
    config_dir = Path.join(tmp, "config")
    File.mkdir_p!(runtime_dir)
    File.mkdir_p!(config_dir)
    File.chmod!(runtime_dir, 0o700)

    # NO_AT_BRIDGE/GTK_A11Y stop xdg-desktop-portal-gtk (activated by ashpd) from calling
    # org.a11y.Bus.GetAddress, which would trigger at-spi-bus-launcher's dbus-broker mode,
    # crash it without systemd, and reset ScreenReaderEnabled back to false.
    base_env = [
      {"XDG_RUNTIME_DIR", runtime_dir},
      {"XDG_CONFIG_HOME", config_dir},
      {"GSETTINGS_BACKEND", "memory"},
      {"NO_AT_BRIDGE", "1"},
      {"GTK_A11Y", "none"}
    ]

    {session_port, session_pid, session_addr} =
      start_daemon!(["--session", "--print-address=1", "--nofork"], base_env, runtime_dir)

    {a11y_port, a11y_pid, a11y_addr} =
      start_daemon!(
        ["--config-file=#{@accessibility_conf}", "--print-address=1", "--nofork"],
        [{"DBUS_SESSION_BUS_ADDRESS", session_addr} | base_env],
        runtime_dir
      )

    reg_port =
      Port.open({:spawn_executable, registryd_path()}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:env,
         Enum.map(
           [{"AT_SPI_BUS_ADDRESS", a11y_addr}, {"DBUS_SESSION_BUS_ADDRESS", session_addr}] ++
             base_env,
           fn {k, v} -> {to_charlist(k), to_charlist(v)} end
         )}
      ])

    {:os_pid, reg_pid} = Port.info(reg_port, :os_pid)
    on_exit(fn -> stop_os_pid(reg_pid, runtime_dir) end)

    try do
      env = [
        {"DBUS_SESSION_BUS_ADDRESS", session_addr},
        {"AT_SPI_BUS_ADDRESS", a11y_addr} | base_env
      ]

      # Wait for at-spi2-registryd to claim org.a11y.atspi.Registry on the a11y bus.
      wait_for_registry!(a11y_addr, env)

      # Enable ScreenReaderEnabled on the private session bus (never touches host dconf).
      {output, 0} =
        System.cmd(
          "dbus-send",
          [
            "--session",
            "--reply-timeout=5000",
            "--print-reply",
            "--dest=org.a11y.Bus",
            "/org/a11y/bus",
            "org.freedesktop.DBus.Properties.Set",
            "string:org.a11y.Status",
            "string:ScreenReaderEnabled",
            "variant:boolean:true"
          ],
          env: env,
          stderr_to_stdout: true
        )

      assert output =~ "method return"
      # Wait for our port to remain alive and double-check ScreenReaderEnabled before launch.
      {check, 0} =
        System.cmd(
          "dbus-send",
          [
            "--session",
            "--reply-timeout=5000",
            "--print-reply",
            "--dest=org.a11y.Bus",
            "/org/a11y/bus",
            "org.freedesktop.DBus.Properties.Get",
            "string:org.a11y.Status",
            "string:ScreenReaderEnabled"
          ],
          env: env,
          stderr_to_stdout: true
        )

      assert check =~ "boolean true"
      fun.(Map.new(env))
    after
      stop_os_process(reg_port, reg_pid, runtime_dir)
      stop_os_process(a11y_port, a11y_pid, runtime_dir)
      stop_os_process(session_port, session_pid, runtime_dir)
      File.rm_rf(tmp)
    end
  end

  defp wait_for_registry!(a11y_addr, env, attempts \\ 40) do
    # Poll NameHasOwner rather than calling the registry directly, so dbus-daemon does
    # not auto-activate the system .service file (which passes --use-gnome-session).
    {output, status} =
      System.cmd(
        "dbus-send",
        [
          "--bus=#{a11y_addr}",
          "--reply-timeout=1000",
          "--print-reply",
          "--dest=org.freedesktop.DBus",
          "/org/freedesktop/DBus",
          "org.freedesktop.DBus.NameHasOwner",
          "string:org.a11y.atspi.Registry"
        ],
        env: env,
        stderr_to_stdout: true
      )

    cond do
      status == 0 and output =~ "boolean true" ->
        :ok

      attempts > 0 ->
        Process.sleep(50)
        wait_for_registry!(a11y_addr, env, attempts - 1)

      true ->
        flunk("at-spi2-registryd did not claim org.a11y.atspi.Registry: #{output}")
    end
  end

  defp with_form(name, env, fun) do
    assert {:ok, %{status: :running}} =
             Launcher.launch(%{
               "command" => @command,
               "cwd" => @root,
               "name" => name,
               "headless" => true,
               "env" => env,
               "timeout" => 600_000
             })

    try do
      {:ok, endpoint} = Apps.endpoint(name)
      fun.(endpoint)
    after
      Launcher.stop(name)
    end
  end

  defp request!(endpoint, command, args \\ %{}) do
    assert {:ok, result} = Client.request(endpoint, command, args, 60_000)
    result
  end

  defp missing(report),
    do:
      for(
        %{"kind" => "missing", "element" => %{"name" => name}} <- report["differences"],
        do: name
      )

  test "AT-SPI follows the form; plain text runs (#102) and textbox value aren't exposed" do
    with_atspi_bus(fn env ->
      with_form("form-atspi", env, fn endpoint ->
        report = request!(endpoint, "os_a11y")

        assert %{"platform" => "linux", "api" => "atspi", "window" => "Controlled Form"} = report

        assert report["snapshot"] ==
                 ~s(- textbox "Display name" #display-name\n) <>
                   ~s(- button "Desktop notifications" #notifications [checked]\n) <>
                   ~s(- button "Save" #save\n)

        # Plain `<text>` has no AccessKit node until #102 lands. In addition,
        # accesskit_atspi_common 0.18.1 only registers org.a11y.atspi.Text when a node
        # supports text ranges (TextRun children), not from node.set_value/1, so the
        # textbox value is nil on AT-SPI until the input exposes text ranges.
        assert missing(report) == @unexposed
        assert report["counts"] == %{"missing" => 3, "value" => 1}

        assert [
                 %{
                   "kind" => "value",
                   "element" => %{"id" => "display-name", "role" => "textbox"},
                   "inspector" => "Ada Lovelace",
                   "os" => nil
                 }
               ] = Enum.filter(report["differences"], &(&1["kind"] == "value"))

        request!(endpoint, "fill", %{"target" => "display-name", "text" => "Grace Hopper"})
        request!(endpoint, "uncheck", %{"target" => "notifications"})
        report = request!(endpoint, "os_a11y", %{"format" => "tree"})

        assert [
                 %{
                   "id" => "display-name",
                   "name" => "Display name",
                   "native" => %{"atspi_role" => "entry"}
                 } = input,
                 %{"id" => "notifications", "native" => %{"atspi_role" => "toggle button"}} =
                   switch,
                 %{"id" => "save", "role" => "button", "native" => %{"atspi_role" => "button"}}
               ] = report["nodes"]

        refute Map.has_key?(input, "value")
        assert switch["checked"] == false
        assert report["counts"] == %{"missing" => 3, "value" => 1}

        assert [
                 %{
                   "kind" => "value",
                   "element" => %{"id" => "display-name"},
                   "inspector" => "Grace Hopper",
                   "os" => nil
                 }
               ] = Enum.filter(report["differences"], &(&1["kind"] == "value"))

        # A headless window is never active: focus isn't compared.
        assert %{"compared" => false, "reason" => "AT-SPI reports" <> _} = report["focus"]
      end)
    end)
  end
end
