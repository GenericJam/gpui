defmodule GPUI.Display.Native.ThemeColorsTest do
  use ExUnit.Case, async: true

  alias GPUI.Display.Native.ThemeColors

  test "no colours are none in either mode" do
    assert ThemeColors.parse(nil) == {:ok, %{light: [], dark: []}}
    assert ThemeColors.parse(%{}) == {:ok, %{light: [], dark: []}}
  end

  test "each mode's colours are kept apart, by name" do
    assert ThemeColors.parse(%{
             light: %{primary: 0x0F766E},
             dark: %{primary: 0, table_selected: 0xFFFFFF}
           }) ==
             {:ok,
              %{
                light: [{"primary", 0x0F766E}],
                dark: [{"primary", 0}, {"table_selected", 0xFFFFFF}]
              }}

    assert ThemeColors.parse(%{dark: %{ring: 1}}) == {:ok, %{light: [], dark: [{"ring", 1}]}}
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
