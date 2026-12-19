defmodule GPUI.Inspector.StateStylesTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.Model

  # A row (a named group) holding a hidden action its hover reveals, with a label inside
  # the action; and an unnamed group whose press tints its child. Numbered in pre-order as
  # the native renderer numbers it: viewport 0, row 1, action 2, label 3, card 4, badge 5.
  defp tree do
    %{
      type: :div,
      attrs: %{},
      children: [
        node(1, [group: "row", states: %{hover: %{background: {:rgb, 0xDBEAFE}}}], [
          node(
            2,
            [visibility: :hidden, states: %{{:group_hover, "row"} => %{visibility: :visible}}],
            [
              node(3, [], [])
            ]
          )
        ]),
        node(4, [group: true], [
          node(5, [states: %{group_active: %{color: {:rgba, 0x11223344}}}], [])
        ])
      ]
    }
  end

  defp node(index, style, children),
    do: %{type: :div, attrs: %{id: "n#{index}", style: style}, children: children}

  defp model(interaction) do
    elements =
      for index <- 1..5 do
        %{
          id: "n#{index}",
          index: index,
          tag: "div",
          x: 0.0,
          y: index * 30.0,
          width: 100.0,
          height: 20.0,
          order: index,
          features: [],
          role: nil,
          label: nil,
          text: nil,
          interaction: Map.get(interaction, index, [])
        }
      end

    model = Model.build(%{frame: 1, width: 400.0, height: 300.0, elements: elements}, tree())
    Map.new(model.elements, &{&1.id, Model.public(&1)})
  end

  test "elements describe their declared state styles for agents" do
    elements = model(%{})

    assert elements["n1"].states == %{"hover" => %{background: "#dbeafe"}}
    assert elements["n2"].states == %{"group-hover/row" => %{visibility: :visible}}
    assert elements["n5"].states == %{"group-active" => %{color: "#11223344"}}
    refute Map.has_key?(elements["n3"], :states)
  end

  test "a hidden element and what is inside it are not visible until a state shows them" do
    idle = model(%{})
    assert idle["n1"].visible
    refute idle["n2"].visible
    refute idle["n3"].visible
    refute Map.has_key?(idle["n2"], :interaction)

    hovered = model(%{1 => ["hover"]})
    assert hovered["n1"].interaction == ["hover"]
    assert hovered["n2"].interaction == ["group-hover/row"]
    assert hovered["n2"].visible
    assert hovered["n3"].visible
  end

  test "a group state follows the nearest group with its name, the unnamed one included" do
    pressed = model(%{4 => ["hover", "active"]})
    assert pressed["n5"].interaction == ["group-active"]
    refute pressed["n2"].visible

    # The row hovered doesn't press the unnamed group.
    assert model(%{1 => ["hover", "active"]})["n5"][:interaction] in [nil, []]
  end
end
