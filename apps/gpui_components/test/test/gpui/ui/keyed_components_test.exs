defmodule GPUI.UI.KeyedComponentsTest do
  # Sets the application-wide :strict_keys.
  use ExUnit.Case, async: false

  import GPUI.Template, only: [sigil_GPUI: 2]

  alias GPUI.UI

  test "with strict_keys off, components keyed nil render under free nil~N ids" do
    Application.put_env(:gpui, :strict_keys, false)
    on_exit(fn -> Application.delete_env(:gpui, :strict_keys) end)

    render = fn items ->
      ~GPUI"""
      <div>
        <UI.button :for={item <- items} :key={item.id} label={item.label} phx-click="open" />
      </div>
      """
    end

    items = [
      %{id: "save", label: "Save"},
      %{id: nil, label: "Open"},
      %{id: "nil~1", label: "Named like a fallback"},
      %{id: nil, label: "Close"}
    ]

    ExUnit.CaptureLog.capture_log(fn ->
      tree = render.(items)

      assert Enum.map(tree.children, &{&1.type, &1.attrs[:id], &1.attrs[:label]}) == [
               {:ui_button, "save", "Save"},
               {:ui_button, "nil~2", "Open"},
               {:ui_button, "nil~1", "Named like a fallback"},
               {:ui_button, "nil~3", "Close"}
             ]

      # The ids the native payload requires: present and unique.
      assert %{children: [_, _, _, _]} = GPUI.Element.to_payload(tree)
    end)
  end
end
