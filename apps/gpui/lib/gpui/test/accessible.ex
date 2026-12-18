defmodule GPUI.Test.Accessible do
  @moduledoc false
  # Native test sessions' accessibility trees (`GPUI.Test.aria_snapshot/2`,
  # `GPUI.Test.accessible/2`): the flat node list the native session reads from AccessKit,
  # nested and shaped as the inspector's accessibility nodes are.

  @doc "Nests the native session's nodes (each with its parent's list index) into trees."
  @spec tree([map()]) :: [map()]
  def tree(nodes) do
    indexed = Enum.with_index(nodes)
    children = Enum.group_by(indexed, fn {node, _index} -> node.parent end, &elem(&1, 1))
    by_index = Map.new(indexed, fn {node, index} -> {index, node} end)
    build(children[nil] || [], children, by_index)
  end

  defp build(indices, children, by_index) do
    Enum.map(indices, fn index ->
      by_index
      |> Map.fetch!(index)
      |> node(build(children[index] || [], children, by_index))
    end)
  end

  defp node(native, children) do
    %{
      role: native.role,
      name: native.name,
      id: native.id,
      value: native.value,
      description: native.description,
      checked: checked(native.checked),
      selected: native.selected,
      expanded: native.expanded,
      focused: native.focused || nil,
      enabled: if(native.disabled, do: false),
      multiline: native[:multiline] || nil,
      live: native.live,
      children: children
    }
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  defp checked("true"), do: true
  defp checked("false"), do: false
  defp checked("mixed"), do: "mixed"
  defp checked(nil), do: nil

  @doc """
  The first node (depth first) that `target` names: an element id, `:focused`, or a
  keyword list or map of `role`, `name` (a string or a regex) and `id`.
  """
  @spec find([map()], String.t() | atom() | keyword() | map()) :: map() | nil
  def find(nodes, target) do
    matches? = matcher(target)

    Enum.find_value(nodes, fn node ->
      if matches?.(node), do: node, else: find(node[:children] || [], target)
    end)
  end

  defp matcher(id) when is_binary(id), do: &(&1[:id] == id)
  defp matcher(:focused), do: &(&1[:focused] == true)

  defp matcher(selector) when is_list(selector) or is_map(selector) do
    selector = Map.new(selector)

    unknown = Map.keys(selector) -- [:role, :name, :id]

    if unknown != [] or selector == %{} do
      raise ArgumentError,
            "expected an element id, :focused, or role:, name: and id: to match; " <>
              "got: #{inspect(selector)}"
    end

    fn node -> Enum.all?(selector, fn {key, wanted} -> same?(node[key], wanted) end) end
  end

  defp matcher(other) do
    raise ArgumentError,
          "expected an element id, :focused, or role:, name: and id: to match; " <>
            "got: #{inspect(other)}"
  end

  defp same?(value, %Regex{} = wanted), do: is_binary(value) and Regex.match?(wanted, value)

  defp same?(value, wanted) when is_atom(wanted) and not is_nil(wanted),
    do: value == to_string(wanted)

  defp same?(value, wanted), do: value == wanted
end
