defmodule GPUI.Template.TitleTest do
  use ExUnit.Case, async: true

  import GPUI.Template, only: [sigil_GPUI: 2]

  test "elements and buttons carry a title to the native renderer" do
    assert %GPUI.Element{type: :div, attrs: attrs, children: [button]} =
             ~GPUI"""
             <div class="truncate" title="Taxes and other documents">
               <button id="place" title="Save to Taxes and other documents" phx-click="pick">Taxes</button>
             </div>
             """

    assert attrs[:title] == "Taxes and other documents"
    assert %GPUI.Element{type: :button, attrs: button_attrs} = button
    assert button_attrs[:title] == "Save to Taxes and other documents"

    assert %{attrs: %{title: "Taxes and other documents"}} =
             GPUI.Element.to_payload(%GPUI.Element{type: :div, attrs: attrs, children: []})
  end

  test "a title must be a string" do
    assert_raise ArgumentError, ~r/title/, fn ->
      title = 42

      GPUI.Element.to_payload(~GPUI"""
      <span title={title}>Taxes</span>
      """)
    end
  end
end
