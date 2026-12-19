defmodule GPUI.Inspector.LocatorTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.Locator

  defp element(index, fields) do
    Map.merge(
      %{index: index, order: index, id: nil, label: nil, name: nil, text: nil, role: nil},
      Map.new(fields)
    )
  end

  test "ids generated at run time are told from ids a person wrote" do
    for id <- [
          "drop-426aec762192fb0d1f0f8e089eedc504",
          "#draft-k3J9xQ2mZ8",
          "upload_1734529876123",
          "6f1d2c3e-8a7b-4c5d-9e0f-123456789abc"
        ],
        do: assert(Locator.generated_id?(id), id)

    for id <- ~w(save row-12 page_2 saveButton loginButton2024 deadbeef section-2024-01),
        do: refute(Locator.generated_id?(id), id)
  end

  test "a target naming nothing suggests the element whose id was generated alike, " <>
         "never an empty text" do
    model = %{
      elements: [
        element(1, tag: "text", text: ""),
        element(2, role: "button", name: "Discard draft", id: "draft-9f3c51d0e2a84b7c"),
        element(3, role: "button", name: "Save", id: "save")
      ]
    }

    assert Locator.one(model, "#draft-426aec762192fb0d1f0f8e089eedc504") ==
             {:error,
              ~s(nothing matches "#draft-426aec762192fb0d1f0f8e089eedc504"; ) <>
                ~s(close: button "Discard draft" #draft-9f3c51d0e2a84b7c)}
  end
end
