defmodule GPUI.Inspector.Coverage.Cover do
  @moduledoc false
  # Erlang's `:cover` for a coverage collection's `cover: true`, called from the
  # collector's process alone (`Collector`), which serializes it.
  #
  # Loading a module's code again purges the version before it, killing every process
  # still running or waiting in it; stopping `:cover` loads the original modules and
  # purges both. So a module is cover-compiled once and stays so until the VM stops:
  # `:cover` is never stopped (whoever started it), a module cover-compiled already is
  # used as it is, and one with old code a process may still run is left out. Counters
  # are never reset either (a `:cover` already running, `mix test --cover`'s, counts for
  # its own report): a collection keeps the counts at its start and reports what ran
  # since, so collections with cover run side by side.

  @compile {:no_warn_undefined, :cover}

  @doc """
  Covers `modules` (those loaded from, or found as, a compiled file): cover-compiles
  those that aren't yet and reads the counts of those that are. Returns what
  `analyse/1` takes, or why it can't.
  """
  @spec start([module()]) :: {:ok, map()} | {:error, String.t()}
  def start(modules) do
    if available?() do
      {coverable, skipped} = Enum.split_with(modules, &coverable?/1)
      {covered, fresh} = Enum.split_with(coverable, &(:code.which(&1) == :cover_compiled))
      compiled = compile(fresh)

      {:ok,
       %{
         modules: Enum.sort(covered ++ compiled),
         skipped: Enum.map(skipped ++ (fresh -- compiled), &inspect/1),
         baseline: Map.new(covered, &{&1, counts(&1)})
       }}
    else
      {:error, "Erlang's :cover isn't available here (the OTP tools application)"}
    end
  end

  # `:cover` is in OTP's tools application, which Mix leaves out of an app's code path
  # unless the app lists it: found in the Erlang installation then.
  defp available? do
    Code.ensure_loaded?(:cover) or
      case Path.wildcard(Path.join([to_string(:code.root_dir()), "lib", "tools-*", "ebin"])) do
        [] ->
          false

        dirs ->
          Code.append_path(Enum.max(dirs))
          Code.ensure_loaded?(:cover)
      end
  end

  # Cover-compiled already, or a compiled file (not code compiled in memory, from a
  # script) of a module without old code: loading the cover-compiled one would purge it.
  defp coverable?(module) do
    case :code.which(module) do
      :cover_compiled -> true
      [_ | _] -> not :erlang.check_old_code(module)
      _none -> false
    end
  end

  defp compile([]), do: []

  defp compile(modules) do
    case :cover.start() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    for {:ok, module} <- List.wrap(:cover.compile_beam(modules)), do: module
  end

  # A covered module's call counts by line and by function, or nil when `:cover` can't
  # read them (it was stopped since).
  defp counts(module) do
    with {:ok, lines} <- :cover.analyse(module, :calls, :line),
         {:ok, calls} <- :cover.analyse(module, :calls, :function) do
      %{
        lines:
          Enum.reduce(lines, %{}, fn
            {{_module, line}, n}, acc when line > 0 -> Map.update(acc, line, n, &(&1 + n))
            _line_zero, acc -> acc
          end),
        functions: Map.new(calls, fn {{_module, name, arity}, n} -> {{name, arity}, n} end)
      }
    else
      _error -> nil
    end
  end

  @doc "Each covered module's lines, those that ran since `start/1` and the functions never called."
  @spec analyse(map()) :: [map()]
  def analyse(%{modules: modules, baseline: baseline}) do
    for module <- modules, %{lines: lines, functions: functions} <- [counts(module)] do
      before = baseline[module] || %{lines: %{}, functions: %{}}

      uncovered =
        for {line, n} <- Enum.sort(lines), not ran?(n, Map.get(before.lines, line, 0)), do: line

      never =
        for {{name, arity} = function, n} <- functions,
            not ran?(n, Map.get(before.functions, function, 0)),
            name = Atom.to_string(name),
            not String.starts_with?(name, ["__", "-"]) and name != "module_info",
            do: "#{name}/#{arity}"

      module_report(inspect(module), map_size(lines), uncovered, Enum.sort(never))
    end
  end

  # Whether code counted `before` at the start and `now` at the end ran in between. A
  # :cover someone else owns may reset its counters meanwhile (`:cover.reset/1`); a count
  # lower than at the start then counts the runs since that reset, so only a positive one
  # is evidence. A reset followed by exactly `before` runs reads as none.
  defp ran?(now, before) when now > before, do: true
  defp ran?(now, before) when now < before, do: now > 0
  defp ran?(_now, _before), do: false

  @doc "One module's entry: `lines` executable, `covered`, `percent` and what never ran."
  @spec module_report(String.t(), non_neg_integer(), [pos_integer()], [String.t()]) :: map()
  def module_report(module, lines, uncovered, never_called) do
    covered = lines - length(uncovered)

    %{
      "module" => module,
      "lines" => lines,
      "covered" => covered,
      "percent" => percent(covered, lines),
      "uncovered_lines" => uncovered,
      "functions_never_called" => never_called
    }
  end

  @doc "`cover` with its `total` over every module."
  @spec totals(map()) :: map()
  def totals(%{"modules" => modules} = cover) do
    lines = Enum.sum_by(modules, & &1["lines"])
    covered = Enum.sum_by(modules, & &1["covered"])

    Map.put(cover, "total", %{
      "lines" => lines,
      "covered" => covered,
      "percent" => percent(covered, lines)
    })
  end

  defp percent(_covered, 0), do: nil
  defp percent(covered, lines), do: Float.round(covered * 100 / lines, 1)
end
