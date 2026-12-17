defmodule GPUI.Native.HaltE2ETest do
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 500_000

  @project_root Mix.Project.project_file() |> Path.dirname()
  @app Path.join(@project_root, "test/support/desktop/halt_app.exs")
  @umbrella_root Path.expand("../..", @project_root)
  @startup_timeout 120_000
  # Printed with GPUI_TRACE_HALT=1 once GPUI's loop has returned and its thread finished,
  # before the VM exits.
  @stopped ~r/gpui: the application stopped and its thread finished \d+ ms after the VM began halting/

  # However the VM halts with flushing, GPUI stops (its windows closed, its loop ended,
  # its thread joined) before the VM exits, while a window is still being drawn, and the
  # exit status is the one asked for. Each halt runs in its own VM (`mix run`, this
  # MIX_ENV, already compiled).
  for {mode, status} <- [halt: 3, stop: 4, end: 0] do
    test "GPUI stops before a VM drawing a native window exits at #{mode}" do
      assert {unquote(status), output} = run_app(unquote(Atom.to_string(mode)))
      assert output =~ @stopped
      refute output =~ "still running"
    end
  end

  # A halt without flushing runs no halt callbacks: GPUI is left running at exit.
  test "a halt without flushing exits with its status, without stopping GPUI" do
    assert {5, output} = run_app("halt_unflushed")
    refute output =~ @stopped
  end

  defp run_app(mode) do
    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: @umbrella_root,
        args: ["run", "--no-compile", @app],
        env:
          [
            {~c"MIX_ENV", to_charlist(Mix.env())},
            {~c"GPUI_HALT_E2E", to_charlist(mode)},
            {~c"GPUI_TRACE_HALT", ~c"1"}
          ] ++ focus_env()
      ])

    await_exit(port, System.monotonic_time(:millisecond) + @startup_timeout, "")
  end

  # On macOS a visible child app takes activation from this VM, and when it exits the
  # system gives it back to the terminal, which then covers the windows of the tests that
  # follow (the driver can't take activation back from another app). Headless, the child
  # still draws its window until the halt but never activates.
  defp focus_env do
    if match?({:unix, :darwin}, :os.type()), do: [{~c"GPUI_HEADLESS", ~c"1"}], else: []
  end

  defp await_exit(port, deadline, output) do
    receive do
      {^port, {:data, data}} ->
        await_exit(port, deadline, output <> data)

      {^port, {:exit_status, status}} ->
        assert output =~ "halting\n", "the app exited (#{status}) before halting:\n#{output}"
        {status, output}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        System.cmd("kill", ["-9", to_string(os_pid)], stderr_to_stdout: true)
        flunk("the app didn't exit:\n#{output}")
    end
  end
end
