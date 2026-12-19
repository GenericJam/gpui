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
  display is in sync, the windows, VM memory and process count, how many warnings and
  errors were logged since the endpoint started, and the `native` library the app loaded
  (`nil` without one): its `variant` (`GPUI.Native.NIF`'s build name, e.g.
  `gpui-component-inspect`), cargo `features`, `profile`, the `source` checkout it was
  built in and its `commit` then (`nil` when unknown), the `path` the operating system
  loaded it from, `built_at` (that file's modification time) and `precompiled`: for a
  precompiled release artifact its `version`, Rust `target`, `variant`, `artifact` (the
  archive's name) and `checksum`, `nil` for a build from source.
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
      },
      native: native_build()
    }
  end

  defp native_build do
    case GPUI.Native.Backend.native_build() do
      {:ok, %{modified: modified} = build} ->
        build
        |> Map.delete(:modified)
        |> Map.put(:built_at, modified && DateTime.to_iso8601(DateTime.from_unix!(modified)))
        |> Map.put(:precompiled, GPUI.Native.Backend.precompiled())

      _unavailable ->
        nil
    end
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
  Recompiles the project and its path dependencies (GPUI itself when the app depends on
  a checkout) in the running application, as `recompile` in IEx, so edited modules are
  loaded, then renders every window again. Needs the app to run under Mix (`mix run`).
  Returns the compile status and the modules that changed.

  A native library can't be replaced in a running VM. When a loaded NIF module (a
  Rustler or RustlerPrecompiled module) was rebuilt on disk, or its sources
  (`@external_resource`s; a precompiled one lists its native sources) are newer
  than it, nothing is compiled and the result says `restart_required: true` with what
  changed: restart the application instead.
  """
  @spec reload(GenServer.server()) :: map()
  def reload(runtime) do
    unless Code.ensure_loaded?(Mix.Project) and Mix.Project.get() do
      raise ArgumentError, "reload needs the application to run under Mix (mix run)"
    end

    case native_changes() do
      [] ->
        recompile(runtime)

      changed ->
        %{
          status: :restart_required,
          restart_required: true,
          native_changed: changed,
          reloaded: [],
          diagnostics: []
        }
    end
  end

  # Loaded NIF modules rebuilt on disk, and their sources changed since they were built.
  defp native_changes do
    nifs =
      for {module, file} <- :code.all_loaded(),
          is_list(file),
          nif?(module),
          do: {module, List.to_string(file)}

    rebuilt = for {module, file} <- nifs, stale?(module, file), do: Path.relative_to_cwd(file)

    edited =
      for {module, file} <- nifs,
          compiled = mtime(file),
          compiled != nil,
          root = project_root(module),
          {:external_resource, sources} <- module.module_info(:attributes),
          source <- sources,
          path = Path.expand(source, root),
          changed = mtime(path),
          changed != nil and changed > compiled,
          uniq: true,
          do: Path.relative_to_cwd(path)

    rebuilt ++ edited
  end

  # External resources are recorded relative to the project that compiled the module (a
  # dependency's own directory), not the running application's.
  defp project_root(module) do
    source = module.module_info(:compile)[:source] |> to_string() |> Path.dirname()

    source
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take_while(&(&1 != Path.dirname(&1)))
    |> Enum.find(source, &File.exists?(Path.join(&1, "mix.exs")))
  end

  # Rustler's on-load hook, or RustlerPrecompiled's for a downloaded library.
  defp nif?(module),
    do:
      function_exported?(module, :rustler_init, 0) or
        function_exported?(module, :load_rustler_precompiled, 0)

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _reason} -> nil
    end
  end

  defp recompile(runtime) do
    before = Map.new(:code.all_loaded(), fn {m, _} -> {m, md5(m)} end)

    # Path dependencies compile through the deps check (`deps.loadpaths`), which ran
    # once when the app started.
    Enum.each(~w(loadpaths deps.loadpaths compile compile.all), &Mix.Task.reenable/1)

    Enum.each(
      Mix.Task.Compiler.compilers(Mix.Project.config()),
      &Mix.Task.reenable("compile.#{&1}")
    )

    {status, diagnostics} = run_compile()

    # Compiled outside the app (a `mix compile` in a terminal): on disk, not loaded yet.
    for {module, file} <- project_modules(), not nif?(module), stale?(module, file) do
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

  defp diagnostic(message) when is_binary(message), do: message
  defp diagnostic(other), do: inspect(other)

  defp line({line, _column}), do: line
  defp line(line), do: line

  defp run_compile do
    case Mix.Task.run("compile", ["--return-errors"]) do
      {status, diagnostics} when is_list(diagnostics) -> {status, diagnostics}
      status when is_atom(status) -> {status, []}
      other -> {:ok, List.wrap(other)}
    end
  rescue
    # A path dependency that fails to compile raises instead of returning diagnostics.
    error in [Mix.Error, CompileError] -> {:error, [Exception.message(error)]}
  end

  defp md5(module) do
    module.module_info(:md5)
  rescue
    UndefinedFunctionError -> nil
  end

  @doc """
  Evaluates Elixir `code` in the application with `runtime` bound to the runtime;
  returns the result inspected.

  Without a `timeout` (`:infinity`) the code runs in the calling process for as long as
  it takes. With one it runs in a process of its own, killed (untrappably) when it
  hasn't returned within `timeout` ms, and `eval` raises saying so. What the code
  raises, throws or exits with is raised here as it was.
  """
  @spec eval(GenServer.server(), String.t(), timeout()) :: map()
  def eval(runtime, code, timeout \\ :infinity) when is_binary(code) do
    binding = [runtime: GenServer.whereis(runtime)]
    evaluate = fn -> elem(Code.eval_string(code, binding), 0) end

    value =
      case timeout == :infinity or within(timeout, evaluate) do
        true -> evaluate.()
        {:ok, value} -> value
        :timeout -> raise "eval didn't return within #{timeout} ms; it was stopped"
      end

    %{result: inspect(value, pretty: true, limit: 200, printable_limit: 4_096)}
  end

  @doc false
  # Runs `fun` in a process of its own: `{:ok, value}`, or `:timeout` once it has run
  # `timeout` ms (it is killed then). What `fun` raises, throws or exits with is raised
  # here as it was.
  @spec within(timeout(), (-> value)) :: {:ok, value} | :timeout when value: term()
  def within(timeout, fun) do
    task =
      Task.async(fn ->
        try do
          {:returned, fun.()}
        catch
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:returned, value}} -> {:ok, value}
      {:ok, {:raised, kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
      {:exit, reason} -> exit(reason)
      nil -> :timeout
    end
  end

  @doc "What this build of the inspector can do here."
  @spec capabilities(GenServer.server()) :: map()
  def capabilities(runtime) do
    state = :sys.get_state(GenServer.whereis(runtime))
    module = state.display_module
    Code.ensure_loaded(module)
    headless = function_exported?(module, :headless?, 0) and module.headless?()

    %{
      commands: GPUI.Inspector.Server.commands(),
      layout: function_exported?(module, :inspect_layout, 2),
      input: function_exported?(module, :inject_input, 3),
      screenshot: function_exported?(module, :capture_window, 3) and captures?(module, state),
      clock: function_exported?(module, :clock, 2),
      environment: function_exported?(module, :environment, 2),
      frame_times: function_exported?(module, :frame_times, 3),
      os_a11y:
        function_exported?(module, :os_accessibility, 2) and GPUI.Inspector.OSA11y.reader?(),
      headless: headless,
      # A person's input to record: real windows on the screen.
      record: function_exported?(module, :observe_input, 2) and not headless,
      reload: Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil,
      os: :os.type() |> Tuple.to_list() |> Enum.map_join("/", &to_string/1)
    }
  end

  defp captures?(module, state),
    do:
      not function_exported?(module, :capture_support, 1) or
        module.capture_support(state.display) == :ok
end
