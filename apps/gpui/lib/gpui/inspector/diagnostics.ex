defmodule GPUI.Inspector.Diagnostics do
  @moduledoc """
  The running application's health, code freshness and an evaluation hook, for
  `GPUI.Inspector.Server`: whether an empty answer from the inspector is evidence, and
  whether the code it runs is the code on disk.

  `eval/2` runs arbitrary code in the application. The endpoint only listens on
  127.0.0.1 behind a random token and only with `GPUI_INSPECT=1`; still, never enable it
  where untrusted users share the machine.
  """

  alias GPUI.Runtime

  @doc """
  The runtime's processes (alive, message queue lengths), its revision and whether the
  display is in sync, the windows, VM memory and process count, and how many warnings and
  errors were logged since the endpoint started.
  """
  @spec health(GenServer.server()) :: map()
  def health(runtime) do
    pid = GenServer.whereis(runtime)
    info = Runtime.info(runtime)
    state = :sys.get_state(pid)
    logs = GPUI.Inspector.Log.since(0, :warning)

    %{
      runtime: process(pid),
      session: process(state.session),
      display: process(state.display),
      display_module: inspect(state.display_module),
      revision: info.revision,
      synchronized: info.synchronized?,
      windows: info.windows,
      vm: %{
        processes: :erlang.system_info(:process_count),
        memory_mb: Float.round(:erlang.memory(:total) / 1_048_576, 1)
      },
      logged: %{
        warnings: Enum.count(logs, &(&1.level == :warning)),
        errors: Enum.count(logs, &(Logger.compare_levels(&1.level, :error) != :lt))
      }
    }
  end

  defp process(pid) when is_pid(pid) do
    case Process.info(pid, [:message_queue_len, :memory, :current_function]) do
      nil ->
        %{alive: false}

      info ->
        %{
          alive: true,
          queue: info[:message_queue_len],
          memory_kb: div(info[:memory], 1024),
          in: inspect(info[:current_function])
        }
    end
  end

  defp process(_other), do: %{alive: false}

  @doc """
  Modules whose loaded code differs from their `.beam` on disk (an edit compiled but not
  loaded, or loaded but since rebuilt), among those under the current project's build
  directory. `fresh: true` means the running code is what is on disk.
  """
  @spec attest() :: map()
  def attest do
    checked = project_modules()
    stale = for {module, file} <- checked, stale?(module, file), do: inspect(module)
    %{fresh: stale == [], checked: length(checked), stale: stale}
  end

  defp project_modules do
    build = Path.expand("_build")

    for {module, file} <- :code.all_loaded(),
        is_list(file),
        file = List.to_string(file),
        String.starts_with?(file, build),
        do: {module, file}
  end

  defp stale?(module, file) do
    case :beam_lib.md5(String.to_charlist(file)) do
      {:ok, {^module, on_disk}} -> on_disk != module.module_info(:md5)
      _unreadable -> false
    end
  end

  @doc """
  Recompiles the project in the running application (as `recompile` in IEx) so edited
  modules are loaded, then renders every window again. Needs the app to run under Mix
  (`mix run`). Returns the compile status and the modules that changed.
  """
  @spec reload(GenServer.server()) :: map()
  def reload(runtime) do
    unless Code.ensure_loaded?(Mix.Project) and Mix.Project.get() do
      raise ArgumentError, "reload needs the application to run under Mix (mix run)"
    end

    before = Map.new(:code.all_loaded(), fn {m, _} -> {m, md5(m)} end)

    Mix.Task.reenable("compile")
    Mix.Task.reenable("compile.all")

    Enum.each(
      Mix.Task.Compiler.compilers(Mix.Project.config()),
      &Mix.Task.reenable("compile.#{&1}")
    )

    {status, diagnostics} = run_compile()

    # Compiled outside the app (a `mix compile` in a terminal): on disk, not loaded yet.
    for {module, file} <- project_modules(), stale?(module, file) do
      :code.purge(module)
      :code.load_file(module)
    end

    # Modules the compiler itself loaded along the way aren't the app's changes.
    reloaded =
      for {module, _} <- :code.all_loaded(),
          Map.has_key?(before, module),
          before[module] != md5(module),
          do: inspect(module)

    _ = Runtime.refresh(runtime)

    %{
      status: status,
      reloaded: Enum.sort(reloaded),
      diagnostics: Enum.map(diagnostics, &diagnostic/1)
    }
  end

  defp diagnostic(%{file: file, position: position, message: message, severity: severity}),
    do: "#{severity}: #{Path.relative_to_cwd(to_string(file))}:#{line(position)}: #{message}"

  defp diagnostic(other), do: inspect(other)

  defp line({line, _column}), do: line
  defp line(line), do: line

  defp run_compile do
    case Mix.Task.run("compile", ["--no-deps-check", "--return-errors"]) do
      {status, diagnostics} when is_list(diagnostics) -> {status, diagnostics}
      status when is_atom(status) -> {status, []}
      other -> {:ok, List.wrap(other)}
    end
  end

  defp md5(module) do
    module.module_info(:md5)
  rescue
    UndefinedFunctionError -> nil
  end

  @doc """
  Evaluates Elixir `code` in the application with `runtime` bound to the runtime;
  returns the result inspected.
  """
  @spec eval(GenServer.server(), String.t()) :: map()
  def eval(runtime, code) when is_binary(code) do
    {value, _binding} = Code.eval_string(code, runtime: GenServer.whereis(runtime))
    %{result: inspect(value, pretty: true, limit: 200, printable_limit: 4_096)}
  end

  @doc "What this build of the inspector can do here."
  @spec capabilities(GenServer.server()) :: map()
  def capabilities(runtime) do
    state = :sys.get_state(GenServer.whereis(runtime))
    module = state.display_module
    Code.ensure_loaded(module)

    %{
      commands: GPUI.Inspector.Server.commands(),
      layout: function_exported?(module, :inspect_layout, 2),
      input: function_exported?(module, :inject_input, 3),
      screenshot: function_exported?(module, :inspect_window, 3),
      reload: Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil,
      os: :os.type() |> Tuple.to_list() |> Enum.map_join("/", &to_string/1)
    }
  end
end
