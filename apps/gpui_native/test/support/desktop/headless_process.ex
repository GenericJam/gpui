defmodule GPUI.TestSupport.Desktop.HeadlessProcess do
  @moduledoc false
  # `test/support/desktop/headless_app.exs` in its own OS process (`mix run`, this
  # MIX_ENV, already compiled; headless mode is chosen once per process), driven over its
  # inspector endpoint. The process is killed when the test exits.

  import ExUnit.Assertions

  alias GPUI.Inspector.Client

  @project_root Mix.Project.project_file() |> Path.dirname()
  @app Path.join(@project_root, "test/support/desktop/headless_app.exs")
  @umbrella_root Path.expand("../..", @project_root)
  @startup_timeout 120_000

  @doc """
  Starts the app titled `title`, its endpoint file in `tmp`; returns its endpoint. Options:
  `:open`, the path its Help, Open and Show buttons hand to the system (default `tmp`),
  `:env`, more environment variables (`{name, value}` strings; a `nil` value unsets it),
  `:app`, another app script under `test/support/desktop/` reading the same variables,
  `:script`, any app script (a path from the umbrella root, such as an example), and
  `headless: false` for windows on the screen.
  """
  @spec start!(String.t(), Path.t(), keyword()) :: map()
  def start!(title, tmp, opts \\ []) do
    endpoint = Path.join(tmp, "endpoint.json")
    File.mkdir_p!(tmp)

    env =
      for {name, value} <- Keyword.get(opts, :env, []),
          do: {to_charlist(name), if(value, do: to_charlist(value), else: false)}

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: @umbrella_root,
        args: ["run", "--no-compile", "--no-halt", app_script(opts)],
        env:
          [
            {~c"MIX_ENV", to_charlist(Mix.env())},
            {~c"GPUI_HEADLESS", if(Keyword.get(opts, :headless, true), do: ~c"1", else: false)},
            {~c"GPUI_INSPECT", ~c"1"},
            {~c"GPUI_INSPECT_FILE", to_charlist(endpoint)},
            {~c"GPUI_HEADLESS_E2E_TITLE", to_charlist(title)},
            {~c"GPUI_HEADLESS_E2E_OPEN", to_charlist(Keyword.get(opts, :open, tmp))}
          ] ++ env
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    # Gone before the next test starts: its windows closing mid-way through another test's
    # window lookup make that lookup fail (X11 BadWindow).
    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", [to_string(os_pid)], stderr_to_stdout: true)
      await_exit(os_pid, System.monotonic_time(:millisecond) + 10_000)
    end)

    connect!(port, endpoint, System.monotonic_time(:millisecond) + @startup_timeout, "")
  end

  defp app_script(opts) do
    case {Keyword.fetch(opts, :script), Keyword.fetch(opts, :app)} do
      {{:ok, script}, _app} -> Path.expand(script, @umbrella_root)
      {:error, {:ok, name}} -> Path.join(@project_root, "test/support/desktop/#{name}")
      {:error, :error} -> @app
    end
  end

  @doc "Runs an inspector command; fails the test with its error."
  @spec request!(map(), String.t(), map()) :: term()
  def request!(wire, command, args \\ %{}) do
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
end
