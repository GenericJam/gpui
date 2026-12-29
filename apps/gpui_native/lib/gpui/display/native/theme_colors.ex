defmodule GPUI.Display.Native.ThemeColors do
  @moduledoc false
  # The `:theme_colors` option of `GPUI.Display.Native`. `native/src/theme_colors.rs` maps
  # each name to what it colours.

  @names ~w(
    background foreground border input ring caret selection
    primary primary_foreground secondary secondary_foreground muted muted_foreground
    popover popover_foreground danger danger_foreground progress_bar overlay
    scrollbar scrollbar_thumb scrollbar_thumb_hover
    table_head table_head_foreground table_row_border
    table_selected table_selected_foreground
  )a

  @type colors :: [{String.t(), 0..0xFFFFFF}]

  @doc "The names an application can give a colour."
  @spec names() :: [atom()]
  def names, do: @names

  @doc "Checks the option and returns each mode's colours as the native library takes them."
  @spec parse(term()) ::
          {:ok, %{light: colors(), dark: colors()}}
          | {:error, {:invalid_theme_colors, String.t()}}
  def parse(nil), do: {:ok, %{light: [], dark: []}}

  def parse(modes) when is_map(modes) do
    with :ok <- check_modes(Map.keys(modes) -- [:light, :dark]),
         {:ok, light} <- parse_mode(:light, Map.get(modes, :light, %{})),
         {:ok, dark} <- parse_mode(:dark, Map.get(modes, :dark, %{})),
         do: {:ok, %{light: light, dark: dark}}
  end

  def parse(other),
    do: invalid("expected a map with :light and :dark colours, got: #{inspect(other)}")

  defp check_modes([]), do: :ok

  defp check_modes([mode | _rest]),
    do: invalid("unknown mode #{inspect(mode)}, expected :light or :dark")

  defp parse_mode(mode, colors) when is_map(colors) do
    case Enum.find_value(colors, &problem/1) do
      nil -> {:ok, Enum.map(colors, fn {name, rgb} -> {Atom.to_string(name), rgb} end)}
      problem -> invalid("#{mode}: #{problem}")
    end
  end

  defp parse_mode(mode, other),
    do: invalid("#{mode}: expected a map of colours, got: #{inspect(other)}")

  defp problem({name, _rgb}) when name not in @names,
    do:
      "unknown colour #{inspect(name)}, expected one of #{Enum.map_join(@names, ", ", &inspect/1)}"

  defp problem({_name, rgb}) when is_integer(rgb) and rgb in 0..0xFFFFFF, do: nil

  defp problem({name, rgb}),
    do: "#{inspect(name)} must be a colour from 0 to 0xFFFFFF, got: #{inspect(rgb)}"

  defp invalid(message), do: {:error, {:invalid_theme_colors, message}}
end
