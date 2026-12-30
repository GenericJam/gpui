defmodule GPUI.Display.Native.ThemeColors do
  @moduledoc false
  # The `:theme_colors` option of `GPUI.Display.Native`. `native/src/theme_colors.rs` maps
  # each name to what it colours.

  @names ~w(
    background foreground border input ring caret selection
    primary primary_foreground secondary secondary_foreground muted muted_foreground
    popover popover_foreground danger danger_foreground progress_bar overlay
    scrollbar scrollbar_thumb scrollbar_thumb_hover
    table_head table_head_foreground table_head_border table_row_border
    table_selected table_selected_foreground table_selected_border
  )a

  @none %{colors: [], overlay_opacity: nil}

  @type mode_colors :: %{
          colors: [{String.t(), 0..0xFFFFFF}],
          overlay_opacity: float() | nil
        }
  @type t :: %{light: mode_colors(), dark: mode_colors()}

  @doc "The names an application can give a colour."
  @spec names() :: [atom()]
  def names, do: @names

  @doc "Whether neither mode has a colour or overlay opacity of the application's own."
  @spec none?(t()) :: boolean()
  def none?(colors), do: colors == %{light: @none, dark: @none}

  @doc "Checks the option and returns each mode's colours as the native library takes them."
  @spec parse(term()) :: {:ok, t()} | {:error, {:invalid_theme_colors, String.t()}}
  def parse(nil), do: {:ok, %{light: @none, dark: @none}}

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

  defp parse_mode(mode, given) when is_map(given) do
    case Enum.find_value(given, &problem/1) do
      nil -> {:ok, mode_colors(Map.pop(given, :overlay_opacity))}
      problem -> invalid("#{mode}: #{problem}")
    end
  end

  defp parse_mode(mode, other),
    do: invalid("#{mode}: expected a map of colours, got: #{inspect(other)}")

  defp mode_colors({opacity, colors}) do
    %{
      colors: Enum.map(colors, fn {name, rgb} -> {Atom.to_string(name), rgb} end),
      overlay_opacity: opacity && opacity / 1
    }
  end

  defp problem({:overlay_opacity, opacity})
       when is_number(opacity) and opacity >= 0 and opacity <= 1,
       do: nil

  defp problem({:overlay_opacity, opacity}),
    do: ":overlay_opacity must be a number from 0.0 to 1.0, got: #{inspect(opacity)}"

  defp problem({name, _rgb}) when name not in @names do
    names = Enum.map_join(@names ++ [:overlay_opacity], ", ", &inspect/1)
    "unknown colour #{inspect(name)}, expected one of #{names}"
  end

  defp problem({_name, rgb}) when is_integer(rgb) and rgb in 0..0xFFFFFF, do: nil

  defp problem({name, rgb}),
    do: "#{inspect(name)} must be a colour from 0 to 0xFFFFFF, got: #{inspect(rgb)}"

  defp invalid(message), do: {:error, {:invalid_theme_colors, message}}
end
