defmodule GPUI.DevServer.Launcher do
  @moduledoc false
  # Starts, stops and restarts application processes for the dev server. Each launched
  # application is a `GPUI.DevServer.Launcher.App` under a dynamic supervisor, named by
  # its handle in a registry.

  use Supervisor

  alias GPUI.DevServer.Launcher.{App, WindowsElixir}

  @registry GPUI.DevServer.Launcher.Registry
  @apps GPUI.DevServer.Launcher.Apps
  @default_command "mix run --no-halt"
  @default_timeout 120_000

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: @registry},
        {DynamicSupervisor, name: @apps, strategy: :one_for_one}
      ],
      strategy: :one_for_all
    )
  end

  @doc "The command `launch/1` runs when none is given."
  @spec default_command() :: String.t()
  def default_command, do: @default_command

  @doc """
  Starts an application process and waits until its inspector endpoint answers.

  `spec` (string keys): `command` (a string split like a shell would, or a list; default
  `mix run --no-halt`), `cwd` (default the server's), `env` (a map of extra environment
  variables), `headless` (`true` runs it with `GPUI_HEADLESS=1`: windows the user never
  sees and their mouse and keyboard can't reach), `name` (the handle; `app-N` otherwise),
  `timeout` (ms to wait for the endpoint). Returns the application's info; its `status`
  is still `starting` when the wait timed out. `restart/2` keeps all of these.
  """
  @spec launch(map()) :: {:ok, map()} | {:error, String.t()}
  def launch(spec) do
    with {:ok, run} <- run_spec(spec),
         {:ok, handle} <- free_handle(spec["name"]),
         {:ok, pid} <- start_app(handle, run) do
      App.await_ready(pid, spec["timeout"] || @default_timeout)
    end
  end

  @doc "Stops the application `handle` (gracefully, then by force); its output is kept."
  @spec stop(String.t()) :: {:ok, map()} | {:error, String.t()}
  def stop(handle), do: with_app(handle, &App.stop/1)

  @doc "Stops and starts the application `handle` again with the same command."
  @spec restart(String.t(), timeout() | nil) :: {:ok, map()} | {:error, String.t()}
  def restart(handle, timeout \\ nil) do
    with_app(handle, fn pid ->
      with {:ok, _stopped} <- App.stop(pid),
           :ok <- App.start_again(pid) do
        App.await_ready(pid, timeout || @default_timeout)
      end
    end)
  end

  @doc """
  The application's captured stdout/stderr: lines after mark `since` (the first `limit`
  of them), or the last `limit` lines without one. `next` is the mark to pass next time.
  """
  @spec output(String.t(), non_neg_integer() | nil, pos_integer() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def output(handle, since \\ nil, limit \\ nil),
    do: with_app(handle, &App.output(&1, since, limit || 200))

  @doc "Every launched application's info, oldest first."
  @spec list() :: [map()]
  def list do
    @apps
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn {_, pid, _, _} ->
      try do
        [App.info(pid)]
      catch
        :exit, _gone -> []
      end
    end)
    |> Enum.sort_by(& &1.launched_at, DateTime)
  end

  @doc """
  The handle host tools act on when none is given: the most recently launched app that is
  still starting or running, else the most recently launched one.
  """
  @spec latest() :: {:ok, String.t()} | {:error, String.t()}
  def latest do
    case Enum.reverse(list()) do
      [] ->
        {:error, "no app has been launched; use launch first"}

      [newest | _] = apps ->
        live = Enum.find(apps, newest, &(&1.status in [:starting, :running]))
        {:ok, live.handle}
    end
  end

  @doc "The launched application `handle`'s info."
  @spec info(String.t()) :: {:ok, map()} | {:error, String.t()}
  def info(handle), do: with_app(handle, &{:ok, App.info(&1)})

  @doc "Forgets a launched application, stopping it first when it still runs."
  @spec remove(String.t()) :: :ok | {:error, String.t()}
  def remove(handle) do
    with_app(handle, fn pid ->
      App.stop(pid)
      DynamicSupervisor.terminate_child(@apps, pid)
      :ok
    end)
  end

  defp with_app(handle, fun) do
    case Registry.lookup(@registry, handle) do
      [{pid, _}] -> fun.(pid)
      [] -> {:error, "no launched app #{inspect(handle)}"}
    end
  catch
    :exit, {:noproc, _} -> {:error, "no launched app #{inspect(handle)}"}
  end

  defp start_app(handle, run) do
    child = {App, handle: handle, run: run, name: {:via, Registry, {@registry, handle}}}

    case DynamicSupervisor.start_child(@apps, child) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, _pid}} -> {:error, "an app named #{handle} is running"}
      {:error, reason} -> {:error, "can't start #{handle}: #{inspect(reason)}"}
    end
  end

  # A named handle may be reused once its earlier app stopped.
  defp free_handle(name) when is_binary(name) and name != "" do
    case info(name) do
      {:ok, %{status: status}} when status in [:exited, :stopped] -> remove(name)
      _ -> :ok
    end

    {:ok, name}
  end

  defp free_handle(_none) do
    taken = MapSet.new(list(), & &1.handle)
    {:ok, Enum.find_value(Stream.iterate(1, &(&1 + 1)), &free("app-#{&1}", taken))}
  end

  defp free(handle, taken), do: if(handle in taken, do: nil, else: handle)

  defp run_spec(spec) do
    cwd = Path.expand(spec["cwd"] || File.cwd!())

    with {:ok, [program | args] = argv} <- argv(spec["command"] || @default_command),
         true <- File.dir?(cwd) || {:error, "no such directory: #{cwd}"},
         {:ok, executable} <- executable(program, cwd),
         {:ok, env} <- env(spec["env"]),
         {:ok, env} <- headless(env, spec["headless"]) do
      {executable, args} = windows_batch(executable, args, env)
      {:ok, %{cwd: cwd, argv: argv, executable: executable, args: args, env: env}}
    end
  end

  # Windows can't start a batch file (`mix.bat`) directly; its command interpreter runs it.
  # `elixir` and `mix` start erl.exe directly instead: cmd.exe would parse their arguments
  # again and break on quotes and parentheses.
  defp windows_batch(executable, args, env) do
    cond do
      not match?({:win32, _}, :os.type()) ->
        {executable, args}

      erl = WindowsElixir.command(executable, args, env) ->
        erl

      String.downcase(Path.extname(executable)) in [".bat", ".cmd"] ->
        {System.find_executable("cmd") || "cmd.exe", ["/c", executable | args]}

      true ->
        {executable, args}
    end
  end

  defp headless(env, headless) when headless in [nil, false], do: {:ok, env}
  defp headless(env, true), do: {:ok, Map.put(env, "GPUI_HEADLESS", "1")}
  defp headless(_env, _other), do: {:error, "headless must be true or false"}

  defp argv(command) when is_binary(command), do: argv(OptionParser.split(command))

  defp argv([_ | _] = argv),
    do: if(Enum.all?(argv, &is_binary/1), do: {:ok, argv}, else: argv(nil))

  defp argv(_other), do: {:error, "command must be a non-empty string or list of strings"}

  defp executable(program, cwd) do
    found =
      if Path.type(program) == :relative and String.contains?(program, ["/", "\\"]),
        do: Path.expand(program, cwd) |> then(&if(File.regular?(&1), do: &1)),
        else: System.find_executable(program)

    if found, do: {:ok, found}, else: {:error, "command not found: #{program}"}
  end

  defp env(nil), do: {:ok, %{}}

  defp env(%{} = env) do
    if Enum.all?(env, fn {k, v} -> is_binary(k) and (is_binary(v) or is_nil(v)) end),
      do: {:ok, env},
      else: {:error, "env must map names to string values"}
  end

  defp env(_other), do: {:error, "env must map names to string values"}
end
