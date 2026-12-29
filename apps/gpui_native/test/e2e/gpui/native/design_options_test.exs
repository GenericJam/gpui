defmodule GPUI.Native.DesignOptionsE2ETest do
  # What an app's own design sets (`tabular-nums`, `shadow-none`, dialog classes, the data
  # table's `cell_padding`, `sort_arrow` and line colours, `scrollbar="always"`), on and
  # off, read from the pixels and bounds of a real headless app.
  use ExUnit.Case, async: false

  import GPUI.TestSupport.Desktop.HeadlessProcess, only: [request!: 2, request!: 3]

  alias GPUI.Inspector.PNG
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  @moduletag :e2e
  @moduletag timeout: 240_000

  @green [0x00, 0xAA, 0x00]
  @dark_green [0x00, 0x66, 0x00]
  @white [0xFF, 0xFF, 0xFF]

  test "each option changes what it says" do
    app = start!(env: [{"GPUI_DESIGN_OPTIONS_E2E", "1"}])
    image = screenshot(app)

    # Four 1s, half an em each at 20 points: the last box ends 2 points short of its 4.
    for id <- ["digits", "rich", "field", "primitive"],
        do: assert_in_delta(digits_width(app, image, id), 32, 1.5)

    assert_in_delta digits_width(app, image, "reset"), 14, 1.5

    # Cells 8 points in, the header's too; the drawn arrow is 8 wide, 6 after the name.
    table = element(app, "table")
    assert element(app, "cell-1")["x"] == table["x"] + 8
    header = %{"x" => table["x"], "y" => table["y"] - 28, "width" => 190, "height" => 26}
    {name_left, _name_right} = ink(app, image, %{header | "width" => 26})
    # A glyph starts a twentieth of an em (12 points) inside its box.
    assert_in_delta name_left, table["x"] + 8 + 0.6, 1
    # "000" in 12 points is 18 wide.
    {arrow_left, arrow_right} = ink(app, image, move(%{header | "width" => 40}, 8 + 18 + 2))
    assert_in_delta arrow_left, table["x"] + 8 + 18 + 6, 1.5
    assert_in_delta arrow_right, table["x"] + 8 + 18 + 6 + 8, 1.5

    # The lines under the header, a row, the selected row and a row with its own colour.
    assert line(app, image, table["y"] - 1) == [0xFF, 0x00, 0x00]
    assert line_under(app, image, "row-1") == [0xFF, 0x00, 0xFF]
    assert line_under(app, image, "row-2") == [0x00, 0x00, 0xC0]
    assert line_under(app, image, "row-4") == [0x00, 0xFF, 0xFF]

    # No shadow under the field.
    assert below(app, image, "field") == @white

    # The dialog: padding 22, 24 and 20, round corners and no shadow.
    request!(app.wire, "click", %{"target" => "ask"})
    request!(app.wire, "expect", %{"target" => "question", "visible" => true})
    request!(app.wire, "settle")
    image = screenshot(app)
    panel = element(app, "question")
    answer = element(app, "answer")
    assert answer["x"] == panel["x"] + 24
    assert answer["x"] + answer["width"] == panel["x"] + panel["width"] - 24
    assert answer["y"] + answer["height"] == panel["y"] + panel["height"] - 20
    backdrop = pixel(app, image, {4, 590})
    assert below(app, image, "question") == backdrop
    # Inside the box but outside a 20 point corner.
    assert pixel(app, image, {panel["x"] + 3, panel["y"] + 3}) == backdrop
  end

  test "scrollbar=\"always\" draws the app's thumb over the content and drives it" do
    app = start!(env: [{"GPUI_DESIGN_OPTIONS_E2E", "1"}])

    # It takes no room; the default one of a `<scroll>` keeps its gutter.
    assert element(app, "over-content")["width"] == 300
    assert element(app, "beside-content")["width"] == 290

    for id <- ["table", "list", "over"] do
      image = screenshot(app)
      view = element(app, id)
      right = 16 + 300
      # 6 wide, 4 from the edge, 6 from the top.
      assert %{"thumb" => [x, y, 6.0, _height]} = view["scroll"]
      assert {x, y} == {right - 10, view["y"] + 6}
      assert pixel(app, image, {right - 7, y + 8}) == @green
      assert pixel(app, image, {right - 2, y + 8}) != @green
      assert pixel(app, image, {right - 7, view["y"] + 2}) != @green

      # Under the pointer it takes the hover colour, and dragging it down scrolls.
      request!(app.wire, "hover", %{"target" => [right - 7, y + 8]})
      request!(app.wire, "settle")
      assert pixel(app, screenshot(app), {right - 7, y + 8}) == @dark_green

      request!(app.wire, "drag", %{"from" => [right - 7, y + 8], "to" => [right - 7, y + 300]})
      request!(app.wire, "settle")
      view = element(app, id)
      assert %{"offset" => [_x, max], "max" => [_max_x, max], "thumb" => thumb} = view["scroll"]
      # At the end it stops 6 short of the bottom.
      [_x, y, _width, height] = thumb
      assert_in_delta y + height, view["y"] + view["height"] - 6, 0.1
    end

    # The default scrollbar of a `<scroll>` takes a given thumb colour too.
    beside = element(app, "beside")
    [x, y, _width, _height] = beside["scroll"]["thumb"]
    assert pixel(app, screenshot(app), {x + 3, y + 8}) == @green
  end

  test "without the options everything is as it was" do
    app = start!([])
    image = screenshot(app)

    for id <- ["digits", "rich", "field", "primitive", "reset"],
        do: assert_in_delta(digits_width(app, image, id), 14, 1.5)

    table = element(app, "table")
    assert element(app, "cell-1")["x"] == table["x"] + 12
    gray = [0xE5, 0xE5, 0xE5]
    assert line(app, image, table["y"] - 1) == gray
    assert line_under(app, image, "row-2") == gray
    assert line_under(app, image, "row-4") == gray
    refute below(app, image, "field") == @white

    for id <- ["table", "list"], do: assert(element(app, id)["scroll"]["thumb"] == nil)
    assert element(app, "over-content")["width"] == 290
    assert [x, y, 6.0, _height] = element(app, "over")["scroll"]["thumb"]
    # Black text, a quarter of it over white.
    [level, level, level] = pixel(app, image, {x + 3, y + 8})
    assert_in_delta level, 0xBF, 4

    request!(app.wire, "click", %{"target" => "ask"})
    request!(app.wire, "expect", %{"target" => "question", "visible" => true})
    request!(app.wire, "settle")
    image = screenshot(app)
    panel = element(app, "question")
    answer = element(app, "answer")
    assert answer["x"] == panel["x"] + 16
    assert answer["y"] + answer["height"] == panel["y"] + panel["height"] - 16
    refute below(app, image, "question") == pixel(app, image, {4, 590})
  end

  defp start!(opts) do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-design-options-e2e-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)

    wire =
      HeadlessProcess.start!(
        "GPUI Design Options E2E #{id}",
        tmp,
        [app: "design_options_app.exs"] ++ opts
      )

    request!(wire, "settle")
    request!(wire, "clock", %{"finish" => true})
    [%{"scale" => scale}] = request!(wire, "windows")
    %{wire: wire, tmp: tmp, scale: scale}
  end

  # How wide the digits of a text or field are drawn, first ink to last, away from the
  # field's border.
  defp digits_width(app, image, id) do
    box = element(app, id)

    area = %{
      "x" => box["x"] + if(id == "field", do: 4, else: 0),
      "y" => box["y"] + 8,
      "width" => 60,
      "height" => 12
    }

    {left, right} = ink(app, image, area)
    right - left
  end

  # The first and last columns of `area` with something dark in them.
  defp ink(%{scale: scale} = app, image, area) do
    columns =
      for column <- 0..trunc(area["width"] * scale - 1),
          x = area["x"] + column / scale,
          Enum.any?(0..trunc(area["height"] - 1), fn row ->
            Enum.sum(pixel(app, image, {x, area["y"] + row})) < 3 * 0x90
          end),
          do: x

    {hd(columns), List.last(columns) + 1 / scale}
  end

  defp move(area, by), do: %{area | "x" => area["x"] + by}

  defp line_under(app, image, id) do
    row = element(app, id)
    line(app, image, row["y"] - 1 + 30)
  end

  # The colour of a line in the table, away from its text.
  defp line(app, image, y), do: pixel(app, image, {116, y})

  defp below(app, image, id) do
    box = element(app, id)
    border = if id == "question", do: 1, else: 0
    pixel(app, image, {box["x"] + box["width"] / 2, box["y"] + box["height"] + border + 1})
  end

  defp element(%{wire: wire}, id) do
    [element] = request!(wire, "find", %{"query" => %{"test_id" => id}})
    element
  end

  defp screenshot(%{wire: wire, tmp: tmp}) do
    path = Path.join(tmp, "window-#{System.unique_integer([:positive])}.png")
    request!(wire, "screenshot", %{"path" => path})
    PNG.decode!(File.read!(path))
  end

  defp pixel(%{scale: scale}, %{width: width, pixels: pixels}, {x, y}) do
    offset = (trunc(y * scale) * width + trunc(x * scale)) * 4
    <<_before::binary-size(^offset), r, g, b, _a, _rest::binary>> = pixels
    [r, g, b]
  end
end
