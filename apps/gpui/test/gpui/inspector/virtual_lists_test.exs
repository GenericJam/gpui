defmodule GPUI.Inspector.VirtualListsTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.Model

  # A virtual collection of four messages, the first two drawn, then a footer. Numbered
  # in pre-order as the native renderer numbers it: root 0, collection 1, then each item
  # and its text (2-3, 4-5, 6-7, 8-9); the fourth also has a click handler (10, its text
  # 11) and a button (12, text 13); footer 14.
  defp tree do
    %{
      type: :div,
      attrs: %{},
      children: [
        %{
          type: :ui_virtual_collection,
          attrs: %{id: "messages", label: "Messages"},
          children: Enum.map(1..4, &message/1)
        },
        %{type: :text, attrs: %{id: "footer"}, children: ["Footer"]}
      ]
    }
  end

  defp message(4) do
    %{
      type: :ui_virtual_item,
      attrs: %{id: "message-4"},
      children: [
        text(["Message ", 4]),
        %{type: :div, attrs: %{"phx-click": "archive"}, children: [text(["Archive"])]},
        %{type: :button, attrs: %{}, children: [text(["Open"])]}
      ]
    }
  end

  defp message(n),
    do: %{type: :ui_virtual_item, attrs: %{id: "message-#{n}"}, children: [text(["Message ", n])]}

  defp text(children), do: %{type: :text, attrs: %{}, children: children}

  defp model do
    elements = [
      element(0, "div", {0, 0, 400, 300}),
      element(1, "ui_virtual_collection", {0, 0, 400, 100},
        id: "messages",
        features: ["scroll"],
        scroll: [0.0, 0.0, 0.0, 120.0]
      ),
      element(2, "ui_virtual_item", {0, 0, 400, 50}, id: "message-1"),
      element(3, "text", {10, 10, 100, 20}, text: "Message 1"),
      element(4, "ui_virtual_item", {0, 50, 400, 50}, id: "message-2"),
      element(5, "text", {10, 60, 100, 20}, text: "Message 2"),
      element(14, "text", {0, 100, 100, 20}, text: "Footer")
    ]

    Model.build(%{frame: 1, width: 400.0, height: 300.0, elements: elements}, tree())
  end

  defp element(index, tag, {x, y, w, h}, extra \\ []) do
    %{
      id: extra[:id],
      index: index,
      tag: tag,
      x: x / 1,
      y: y / 1,
      width: w / 1,
      height: h / 1,
      order: index,
      features: extra[:features] || [],
      role: nil,
      label: nil,
      text: extra[:text],
      scroll: extra[:scroll]
    }
  end

  test "a virtual collection reads as a list of list items named by their text" do
    model = model()
    by_id = Map.new(model.elements, &{&1.id, &1})

    assert %{role: "list", name: "Messages", scroll: %{max: [_, 120.0]}} = by_id["messages"]
    assert %{role: "listitem", name: "Message 2", visible: true} = by_id["message-2"]
    assert %{role: "text", id: "footer"} = by_id["footer"]

    assert [
             %{
               role: "list",
               id: "messages",
               children: [%{role: "listitem", name: "Message 1"}, %{name: "Message 2"}]
             },
             %{role: "text", name: "Footer"}
           ] = Model.aria(model, 0)
  end

  test "what the collection doesn't draw is offstage, with the item to scroll it to" do
    model = model()
    offstage = Map.new(Model.offstage(model), &{&1.index, &1})

    # The undrawn items and their text; nothing drawn, nothing outside the collection.
    assert offstage |> Map.keys() |> Enum.sort() == Enum.to_list(6..13)

    assert %{id: "message-4", role: "listitem", name: "Message 4 Archive Open", visible: false} =
             offstage[8]

    assert offstage[8].reveal == %{collection: 1, item: 8}
    assert Model.item_position(model, offstage[8]) == 3

    assert %{role: "text", name: "Message 3", reveal: %{collection: 1, item: 6}} = offstage[7]
    assert Model.item_position(model, offstage[7]) == 2
  end

  test "what isn't drawn reads as it would drawn: a click handler or a <button> is a button" do
    offstage = Map.new(Model.offstage(model()), &{&1.index, &1})

    assert %{role: "button", name: "Archive", reveal: %{item: 8}} = offstage[10]
    assert %{role: "button", name: "Open", reveal: %{item: 8}} = offstage[12]
  end
end
