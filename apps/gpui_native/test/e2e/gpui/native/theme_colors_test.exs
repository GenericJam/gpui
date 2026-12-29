defmodule GPUI.Native.ThemeColorsE2ETest do
  # The `:theme_colors` display option in a real headless app, read from the pixels of its
  # window, which stays open while the theme changes.
  use ExUnit.Case, async: false

  import GPUI.TestSupport.Desktop.HeadlessProcess, only: [request!: 2, request!: 3]

  alias GPUI.Inspector.PNG
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  @moduletag :e2e
  @moduletag timeout: 240_000

  test "the app's colours are drawn in each mode and survive switching" do
    app = start!(env: [{"GPUI_THEME_COLORS_E2E", "1"}])

    light = %{
      selected: 0xCCFBF1,
      header: 0xFDE68A,
      line: 0xBE185D,
      input: 0x0F766E,
      progress: 0x7C3AED
    }

    dark = %{
      selected: 0x134E4A,
      header: 0x78350F,
      line: 0xF9A8D4,
      input: 0x2DD4BF,
      progress: 0xC4B5FD
    }

    assert_colors(app, light)
    set_theme!(app, :dark)
    assert_colors(app, dark)
    set_theme!(app, :light)
    assert_colors(app, light)

    # The page's 0x808080 behind the dialog, under half of 0x0E131B, then a quarter of red.
    open_dialog!(app)
    assert_backdrop(app, 0x474A4E)
    set_theme!(app, :dark)
    assert_backdrop(app, 0xA06060)
  end

  test "without colours the components draw what they always did" do
    app = start!([])

    assert_colors(app, %{
      selected: 0x1D4ED8,
      header: 0xE5E5E5,
      line: 0xE5E5E5,
      input: 0xE5E5E5,
      progress: 0x171717
    })

    set_theme!(app, :dark)

    assert_colors(app, %{
      selected: 0x1D4ED8,
      header: 0x262626,
      line: 0x262626,
      input: 0x2F2F2F,
      progress: 0xFAFAFA
    })

    # The dialog's layer: a twentieth of black over white in light, a fifth over 0x0A0A0A.
    open_dialog!(app)
    assert_backdrop(app, 0x080808)
    set_theme!(app, :light)
    assert_backdrop(app, 0xF2F2F2)
  end

  defp start!(opts) do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-theme-colors-e2e-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)

    wire =
      HeadlessProcess.start!(
        "GPUI Theme Colors E2E #{id}",
        tmp,
        [app: "theme_colors_app.exs"] ++ opts
      )

    request!(wire, "settle")
    [%{"scale" => scale}] = request!(wire, "windows")
    %{wire: wire, tmp: tmp, scale: scale}
  end

  defp set_theme!(%{wire: wire}, mode) do
    request!(wire, "eval", %{
      "code" =>
        ":ok = GPUI.Display.Native.set_theme(GPUI.TestSupport.ThemeColorsApp.Display, #{inspect(mode)})"
    })

    request!(wire, "settle")
  end

  defp assert_colors(%{wire: wire, scale: scale} = app, expected) do
    table = element(wire, "table")
    row = element(wire, "two")
    field = element(wire, "field")
    progress = element(wire, "progress")

    points = %{
      selected: {row["x"] + 4, row["y"] + 4},
      # The table's box is that of its rows; the header is above them.
      header: {table["x"] + 4, table["y"] - 4},
      # The bottom border of the row above.
      line: {row["x"] + 4, row["y"] - 0.5},
      input: {field["x"] + 0.5, field["y"] + field["height"] / 2},
      progress: {progress["x"] + 40, progress["y"] + progress["height"] - 4}
    }

    image = screenshot(app)
    for {part, rgb} <- expected, do: assert_pixel(image, part, points[part], scale, rgb)
  end

  defp open_dialog!(%{wire: wire}) do
    request!(wire, "click", %{"target" => "ask"})
    request!(wire, "expect", %{"target" => "question", "visible" => true})
    request!(wire, "clock", %{"finish" => true})
  end

  # The window's bottom left corner, which the dialog leaves free.
  defp assert_backdrop(%{scale: scale} = app, rgb),
    do: assert_pixel(screenshot(app), :backdrop, {4, 390}, scale, rgb)

  defp assert_pixel(image, part, point, scale, rgb) do
    <<r, g, b>> = <<rgb::24>>
    actual = pixel(image, point, scale)

    assert Enum.all?(Enum.zip([r, g, b], actual), fn {a, b} -> abs(a - b) <= 1 end),
           "#{part}: expected #{inspect([r, g, b])}, drawn #{inspect(actual)}"
  end

  defp screenshot(%{wire: wire, tmp: tmp}) do
    path = Path.join(tmp, "window-#{System.unique_integer([:positive])}.png")
    request!(wire, "screenshot", %{"path" => path})
    PNG.decode!(File.read!(path))
  end

  defp element(wire, id) do
    [element] = request!(wire, "find", %{"query" => %{"test_id" => id}})
    element
  end

  defp pixel(%{width: width, pixels: pixels}, {x, y}, scale) do
    offset = (trunc(y * scale) * width + trunc(x * scale)) * 4
    <<_before::binary-size(^offset), r, g, b, _a, _rest::binary>> = pixels
    [r, g, b]
  end
end
