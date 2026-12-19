defmodule GPUI.Native.StateStylesE2ETest do
  # State styles (`hover:`, `active:`, `focus-visible:`, `focus-within:`, `group-hover:`)
  # in a real headless app, driven as an agent drives it: over its inspector endpoint,
  # each state asserted from the layout (`states`, `interaction`, `visible`) and from the
  # window's pixels.
  use ExUnit.Case, async: false

  import GPUI.TestSupport.Desktop.HeadlessProcess, only: [request!: 2, request!: 3]

  alias GPUI.Inspector.PNG
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  @moduletag :e2e
  @moduletag timeout: 240_000

  @white {255, 255, 255}
  @row_hover {0xDB, 0xEA, 0xFE}
  @press {0xE5, 0xE7, 0xEB}
  @pressed {0x1E, 0x40, 0xAF}
  @gray {0xF3, 0xF4, 0xF6}
  @keyed {0x16, 0xA3, 0x4A}
  @ring {0x60, 0xA5, 0xFA}
  @field_focus {0xFE, 0xF3, 0xC7}

  setup do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-state-styles-e2e-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)
    wire = HeadlessProcess.start!("GPUI State Styles E2E #{id}", tmp, app: "state_styles_app.exs")
    request!(wire, "settle")
    [%{"scale" => scale}] = request!(wire, "windows")
    %{wire: wire, tmp: tmp, scale: scale}
  end

  test "hover, group-hover, active, focus-visible and focus-within paint and report their state",
       %{wire: wire} = context do
    # Declared state styles are part of the element's description.
    assert %{"states" => %{"hover" => %{"background" => "#dbeafe"}}} = element(wire, "row")

    assert %{"states" => %{"group-hover/row" => %{"visibility" => "visible"}}} =
             element(wire, "remove")

    # Hover: the row's background, and the hidden action inside it shows.
    request!(wire, "expect", %{"target" => "remove", "visible" => false})
    assert pixel(context, "row", :inside) == @white

    request!(wire, "hover", %{"target" => "row"})
    request!(wire, "expect", %{"target" => "row", "interaction" => "hover"})
    request!(wire, "expect", %{"target" => "remove", "interaction" => "group-hover/row"})
    request!(wire, "expect", %{"target" => "remove", "visible" => true})
    assert pixel(context, "row", :inside) == @row_hover

    # Active only while the button is held.
    assert pixel(context, "press", :inside) == @press
    request!(wire, "down", %{"target" => "press"})
    request!(wire, "expect", %{"target" => "press", "interaction" => ["hover", "active"]})
    assert pixel(context, "press", :inside) == @pressed
    request!(wire, "up", %{"target" => "press"})
    request!(wire, "expect", %{"target" => "status", "text" => "Clicked: pressed"})
    refute "active" in element(wire, "press")["interaction"]
    assert pixel(context, "press", :inside) == @press

    # A click focuses the list item but isn't keyboard focus: no focus-visible style.
    request!(wire, "click", %{"target" => "keyed"})
    request!(wire, "expect", %{"target" => "keyed", "focused" => true})
    assert "focus" in element(wire, "keyed")["interaction"]
    refute "focus-visible" in element(wire, "keyed")["interaction"]
    assert pixel(context, "keyed", :edge) == @gray

    # Tab moves on with the keyboard: the plain button shows the default ring, inside its
    # bounds, and nothing moves.
    ringed = element(wire, "ringed")
    label = boxes(wire, %{"text" => "Ringed", "within" => "ringed"})
    request!(wire, "press", %{"key" => "tab"})
    request!(wire, "expect", %{"target" => "ringed", "interaction" => "focus-visible"})
    assert pixel(context, "ringed", :edge) == @ring
    assert pixel(context, "ringed", :inside) == @gray
    assert bounds(element(wire, "ringed")) == bounds(ringed)
    assert boxes(wire, %{"text" => "Ringed", "within" => "ringed"}) == label

    # Back with the keyboard: the author's focus-visible style replaces the ring.
    request!(wire, "press", %{"key" => "shift-tab"})
    request!(wire, "expect", %{"target" => "keyed", "interaction" => "focus-visible"})
    assert pixel(context, "keyed", :edge) == @keyed
    assert pixel(context, "keyed", :inside) == @keyed

    # Focus within: the field's box while its input has the focus, not before.
    assert pixel(context, "field", :inside) == @gray
    request!(wire, "click", %{"target" => "name"})
    request!(wire, "expect", %{"target" => "field", "interaction" => "focus-within"})
    assert pixel(context, "field", :inside) == @field_focus

    # A plain element with only a pressed style (no click handler) is pressed too.
    assert pixel(context, "plain-press", :inside) == @press
    request!(wire, "down", %{"target" => "plain-press"})
    request!(wire, "expect", %{"target" => "plain-press", "interaction" => "active"})
    assert pixel(context, "plain-press", :inside) == @pressed
    request!(wire, "up", %{"target" => "plain-press"})

    # A press on a group: its plain member follows it, and a hidden member shows.
    request!(wire, "expect", %{"target" => "peek", "visible" => false})
    request!(wire, "down", %{"target" => %{"test_id" => "pressgroup", "position" => [280, 15]}})
    request!(wire, "expect", %{"target" => "follower", "interaction" => "group-active"})
    request!(wire, "expect", %{"target" => "peek", "visible" => true})
    assert pixel(context, "follower", :inside) == @pressed
    assert pixel(context, "peek", :inside) == @keyed
    request!(wire, "up", %{"target" => "pressgroup"})
    request!(wire, "expect", %{"target" => "peek", "visible" => false})

    # Contrast is checked against the background a state paints: white text turns
    # unreadable on the hover background.
    assert contrast_findings(wire) == []
    request!(wire, "hover", %{"target" => "contrast"})
    request!(wire, "expect", %{"target" => "contrast", "interaction" => "hover"})
    assert [_finding] = contrast_findings(wire)

    # An open select's option rows (parts numbered among themselves) leave the states of
    # the tree's elements alone.
    request!(wire, "click", %{"target" => "lang"})

    request!(wire, "expect", %{
      "target" => %{"role" => "option", "name" => "Zig"},
      "visible" => true
    })

    request!(wire, "expect", %{"target" => "root", "interaction" => "hover"})

    for option <- request!(wire, "find", %{"query" => %{"role" => "option"}}),
        do: refute(Map.has_key?(option, "interaction"))
  end

  defp contrast_findings(wire) do
    %{"findings" => findings} =
      request!(wire, "a11y_audit", %{"within" => "contrast", "rules" => ["contrast"]})

    findings
  end

  defp element(wire, "" <> id), do: element(wire, %{"test_id" => id})

  defp element(wire, selector) do
    [element] = request!(wire, "find", %{"query" => selector})
    element
  end

  defp bounds(element), do: Map.take(element, ~w(x y width height))

  defp boxes(wire, selector),
    do: wire |> request!("find", %{"query" => selector}) |> Enum.map(&bounds/1)

  # A pixel of the element as the window draws it: 1 point inside its left edge, half way
  # down (`:edge`, where a focus ring is), or 4 points in from its top-left (`:inside`).
  defp pixel(%{wire: wire, tmp: tmp, scale: scale}, id, where) do
    %{"x" => x, "y" => y, "height" => height} = element(wire, id)
    {px, py} = if where == :edge, do: {x + 1, y + height / 2}, else: {x + 4, y + 4}
    path = Path.join(tmp, "window-#{System.unique_integer([:positive])}.png")
    request!(wire, "screenshot", %{"path" => path})
    %{width: width, pixels: pixels} = PNG.decode!(File.read!(path))
    offset = (trunc(py * scale) * width + trunc(px * scale)) * 4
    <<_before::binary-size(^offset), r, g, b, _a, _rest::binary>> = pixels
    {r, g, b}
  end
end
