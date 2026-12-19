defmodule GPUI.Inspector.Coverage.Cover do
  @moduledoc false
  # Erlang's `:cover` for a coverage collection's `cover: true`: the application's
  # compiled modules run cover-compiled until the collection stops, when they are loaded
  # from their files again. `:cover` is one per VM, so one collection at a time.

  @compile {:no_warn_undefined, :cover}

  @doc """
  Cover-compiles `modules` (those with a compiled file). Returns what `stop/1` and
  `analyse/1` take, or why it can't.
  """
  @spec start([module()]) :: {:ok, map()} | {:error, String.t()}
  def start(modules) do
    cond do
      not available?() ->
        {:error, "Erlang's :cover isn't available here (the OTP tools application)"}

      running?() and :cover.modules() != [] ->
        {:error,
         "Erlang's :cover is already covering modules (another coverage collection with " <>
           "cover, or mix test --cover); stop it first"}

      true ->
        {compilable, skipped} = Enum.split_with(modules, &compiled_file?/1)
        {:ok, _pid} = ensure_started()

        compiled =
          for {:ok, module} <- List.wrap(:cover.compile_beam(compilable)), do: module

        {:ok,
         %{modules: compiled, skipped: Enum.map(skipped ++ (compilable -- compiled), &inspect/1)}}
    end
  end

  defp running?, do: is_pid(Process.whereis(:cover_server))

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

  defp ensure_started do
    case :cover.start() do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
    end
  end

  # A module loaded from a file (not one compiled in memory, from a script).
  defp compiled_file?(module), do: match?([_ | _], :code.which(module))

  @doc "Each covered module's lines, those that ran and the functions never called."
  @spec analyse(map()) :: [map()]
  def analyse(%{modules: modules}) do
    for module <- modules do
      {:ok, lines} = :cover.analyse(module, :coverage, :line)
      {:ok, calls} = :cover.analyse(module, :calls, :function)

      lines = for {{_module, line}, counts} <- lines, line > 0, do: {line, counts}

      uncovered =
        lines
        |> Enum.group_by(&elem(&1, 0), fn {_line, {covered, _not}} -> covered end)
        |> Enum.filter(fn {_line, covered} -> Enum.all?(covered, &(&1 == 0)) end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      never =
        for {{_module, name, arity}, 0} <- calls,
            name = Atom.to_string(name),
            not String.starts_with?(name, ["__", "-"]) and name != "module_info",
            do: "#{name}/#{arity}"

      total = lines |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length()
      module_report(inspect(module), total, uncovered, Enum.sort(never))
    end
  end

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

  @doc """
  Stops covering: `:cover` stops (unloading the cover-compiled modules) and the modules
  are loaded from their files again.
  """
  @spec stop(map()) :: :ok
  def stop(%{modules: modules}) do
    if running?(), do: :cover.stop()
    Enum.each(modules, &:code.ensure_loaded/1)
    :ok
  end
end
