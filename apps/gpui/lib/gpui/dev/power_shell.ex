defmodule GPUI.Dev.PowerShell do
  @moduledoc false
  # Runs a PowerShell script (Windows) and returns what it printed. A run that doesn't
  # finish in time is terminated with its child processes: closing a port on Windows
  # leaves the program running.

  @doc """
  Runs `script` with the extra environment `env`. `:error` when PowerShell is missing,
  can't start, exits non-zero or doesn't finish within `timeout` ms.
  """
  @spec run(String.t(), [{String.t(), String.t()}], non_neg_integer()) ::
          {:ok, String.t()} | :error
  def run(script, env, timeout) do
    case System.find_executable("powershell") do
      nil -> :error
      powershell -> start(powershell, script, env, timeout)
    end
  end

  defp start(powershell, script, env, timeout) do
    # Progress records would reach the console as CLIXML on stderr.
    encoded =
      ("$ProgressPreference = 'SilentlyContinue'\n" <> script)
      |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
      |> Base.encode64()

    port =
      Port.open({:spawn_executable, powershell}, [
        :binary,
        :exit_status,
        :hide,
        args: ["-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
        env: Enum.map(env, fn {name, value} -> {~c"#{name}", ~c"#{value}"} end)
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} -> os_pid
        nil -> nil
      end

    collect(port, os_pid, System.monotonic_time(:millisecond) + timeout, [])
  rescue
    ErlangError -> :error
  end

  defp collect(port, os_pid, deadline, output) do
    receive do
      {^port, {:data, data}} -> collect(port, os_pid, deadline, [output, data])
      {^port, {:exit_status, 0}} -> {:ok, IO.iodata_to_binary(output)}
      {^port, {:exit_status, _failed}} -> :error
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        terminate(port, os_pid)
        :error
    end
  end

  defp terminate(port, os_pid) do
    if os_pid,
      do: System.cmd("taskkill", ["/F", "/T", "/PID", to_string(os_pid)], stderr_to_stdout: true)

    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end
end
