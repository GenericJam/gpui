defmodule GPUI.Display.Native.ThemeColorsTest do
  use ExUnit.Case, async: true

  alias GPUI.Display.Native.ThemeColors

  @none %{colors: [], overlay_opacity: nil}

  test "no colours are none in either mode" do
    for option <- [nil, %{}, %{light: %{}}] do
      assert {:ok, colors} = ThemeColors.parse(option)
      assert colors == %{light: @none, dark: @none}
      assert ThemeColors.none?(colors)
    end
  end

  test "each mode's colours are kept apart, by name" do
    assert {:ok, colors} =
             ThemeColors.parse(%{
               light: %{primary: 0x0F766E, overlay_opacity: 1},
               dark: %{primary: 0, table_selected: 0xFFFFFF}
             })

    refute ThemeColors.none?(colors)
    assert colors.light == %{colors: [{"primary", 0x0F766E}], overlay_opacity: 1.0}

    assert %{colors: dark, overlay_opacity: nil} = colors.dark
    assert Enum.sort(dark) == [{"primary", 0}, {"table_selected", 0xFFFFFF}]
  end

  test "an overlay opacity alone is something the application gave" do
    assert {:ok, colors} = ThemeColors.parse(%{dark: %{overlay_opacity: 0.5}})
    assert colors == %{light: @none, dark: %{colors: [], overlay_opacity: 0.5}}
    refute ThemeColors.none?(colors)
  end

  test "an unknown name is an error naming it and the mode" do
    assert message(%{light: %{primary: 0}, dark: %{primry: 0}}) =~
             "dark: unknown colour :primry, expected one of :background,"

    assert message(%{light: %{"primary" => 0}}) =~ ~s(unknown colour "primary")
  end

  test "a value that isn't 0xRRGGBB is an error naming the colour" do
    for value <- [-1, 0x1000000, 1.0, "#0F766E", nil, {15, 118, 110}] do
      assert message(%{light: %{input: value}}) ==
               "light: :input must be a colour from 0 to 0xFFFFFF, got: #{inspect(value)}"
    end
  end

  test "an overlay opacity outside 0.0..1.0 is an error naming it" do
    for value <- [-0.1, 1.1, 50, "0.5", nil] do
      assert message(%{dark: %{overlay_opacity: value}}) ==
               "dark: :overlay_opacity must be a number from 0.0 to 1.0, got: #{inspect(value)}"
    end
  end

  test "anything but maps of :light and :dark colours is an error" do
    assert message(%{lihgt: %{}}) == "unknown mode :lihgt, expected :light or :dark"
    assert message(primary: 0) =~ "expected a map with :light and :dark colours"
    assert message(%{light: [primary: 0]}) =~ "light: expected a map of colours"
  end

  @tag :native
  test "a display given a wrong colour doesn't start and says which" do
    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_theme_colors, "light: unknown colour :primry" <> _names}} =
             GPUI.Display.Native.start_link(theme_colors: %{light: %{primry: 0}})
  end

  defp message(option) do
    assert {:error, {:invalid_theme_colors, message}} = ThemeColors.parse(option)
    message
  end
end
