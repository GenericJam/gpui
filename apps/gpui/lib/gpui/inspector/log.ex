defmodule GPUI.Inspector.Log do
  @moduledoc """
  A bounded buffer of recent `Logger` messages for `GPUI.Inspector`: mark a point, act,
  then read what was logged since (`GPUI.Inspector.Server` installs it with the endpoint).

  Each entry has a rising `seq`, `time`, `level`, `message` and, when known, `module`,
  `function` and `line`. The buffer keeps the last #{1_000} entries.
  """

  @table __MODULE__
  @handler :gpui_inspector_log
  @limit 1_000

  @doc "Starts buffering log messages (idempotent); the buffer lives as long as the caller."
  @spec install() :: :ok
  def install do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:ordered_set, :public, :named_table])
      :ets.insert(@table, {:seq, 0})
    end

    case :logger.add_handler(@handler, __MODULE__, %{level: :all}) do
      :ok -> :ok
      {:error, {:already_exist, @handler}} -> :ok
    end
  end

  @doc "Stops buffering and drops the buffer."
  @spec uninstall() :: :ok
  def uninstall do
    _ = :logger.remove_handler(@handler)
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
    :ok
  end

  @doc "The current position: entries logged after it have a greater `seq`."
  @spec mark() :: non_neg_integer()
  def mark do
    case :ets.whereis(@table) do
      :undefined -> 0
      _table -> :ets.lookup_element(@table, :seq, 2)
    end
  end

  @doc "Entries after `since` (a mark), at or above `level` (`:debug` by default), oldest first."
  @spec since(non_neg_integer(), Logger.level()) :: [map()]
  def since(since \\ 0, level \\ :debug) do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _table ->
        :ets.select(@table, [{{{:entry, :"$1"}, :"$2"}, [{:>, :"$1", since}], [:"$2"]}])
        |> Enum.filter(&(Logger.compare_levels(&1.level, level) != :lt))
    end
  end

  @doc false
  # :logger handler callback.
  def log(%{level: level, msg: msg, meta: meta}, _config) do
    if :ets.whereis(@table) != :undefined do
      seq = :ets.update_counter(@table, :seq, 1)
      {module, function, line} = location(meta)

      :ets.insert(
        @table,
        {{:entry, seq},
         %{
           seq: seq,
           time: meta |> Map.get(:time, :os.system_time(:microsecond)) |> format_time(),
           level: level,
           message: message(msg),
           module: module,
           function: function,
           line: line
         }}
      )

      if seq > @limit, do: :ets.delete(@table, {:entry, seq - @limit})
    end

    :ok
  rescue
    # A handler that raises is removed by :logger; losing one entry is better. The table
    # can go between the check and the insert, and a message can be malformed chardata.
    _error in [ArgumentError, Protocol.UndefinedError] -> :ok
  end

  defp location(%{mfa: {module, function, arity}} = meta),
    do: {inspect(module), "#{function}/#{arity}", meta[:line]}

  defp location(meta), do: {nil, nil, meta[:line]}

  defp message({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp message({:report, report}), do: inspect(report, limit: 50)

  defp message({format, args}) when is_list(args),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()

  defp message(other), do: inspect(other)

  defp format_time(microseconds) do
    microseconds
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_iso8601()
  end
end
