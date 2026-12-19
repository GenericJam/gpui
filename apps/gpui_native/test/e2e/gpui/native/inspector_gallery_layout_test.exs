GPUI.TestSupport.Examples.load!(:component_gallery)

defmodule GPUI.Native.InspectorGalleryLayoutE2ETest do
  # Every component, as the component gallery shows it, is laid out at its own place in the
  # rendered tree: the inspector matches the native layout to the tree by position, and a
  # component that draws more or fewer elements than it has tree nodes shifts every
  # element after it onto its neighbours' ids and roles (#63).
  use ExUnit.Case, async: false

  alias Examples.ComponentGallery.Catalog
  alias GPUI.Inspector.{Drawn, Model}
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  # Stories whose overlay opens on `story:<id>:open`: checked closed and open.
  @overlays ~w(popover dialog menu)

  setup context do
    Application.put_env(:gpui, :inspect, true)
    on_exit(fn -> Application.delete_env(:gpui, :inspect) end)
    Desktop.setup(context, [])
  end

  test "every gallery story's layout stands at its tree positions", %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: Examples.ComponentGallery.App)
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows

    problems =
      Enum.flat_map(Catalog.entries(), fn story ->
        GPUI.Test.click(runtime, "story-#{story.id}")
        closed = misplaced(story.id, drawn!(runtime, window_id))

        if story.id in @overlays do
          GPUI.Test.click(runtime, "story:#{story.id}:open")
          closed ++ misplaced("#{story.id} (open)", drawn!(runtime, window_id))
        else
          closed
        end
      end)

    assert problems == [], Enum.join(problems, "\n")
  end

  defp drawn!(runtime, window_id) do
    {:ok, drawn} = Drawn.read(runtime, window_id, Drawn.budget(5_000))
    drawn
  end

  # What is out of place in a drawn window: two elements at one tree position, an element
  # whose id isn't the id of the tree node at its position, or one of another kind.
  defp misplaced(story, %{layout: layout, tree: tree}) do
    model = Model.build(layout, tree)
    recorded = Map.new(layout.elements, &{&1.order, &1})

    # Parts drawn outside the tree (an open select's options, a popup menu's items) are
    # numbered past it.
    in_tree = Enum.filter(model.elements, &is_map_key(model.nodes, &1.index))

    duplicates =
      in_tree
      |> Enum.frequencies_by(& &1.index)
      |> Enum.filter(fn {_index, count} -> count > 1 end)
      |> Enum.map(fn {index, count} ->
        "#{story}: #{count} elements at tree position #{index} (#{node_name(model, index)})"
      end)

    wrong_ids =
      for element <- in_tree,
          %{id: id, tag: tag} when is_binary(id) <- [recorded[element.order]],
          model.nodes[element.index].attrs[:id] != id do
        "#{story}: #{tag} ##{id} recorded at tree position #{element.index}, " <>
          "which is #{node_name(model, element.index)}"
      end

    wrong_kinds =
      for element <- in_tree,
          %{tag: tag} = record = recorded[element.order],
          not same_kind?(tag, model.nodes[element.index].type) do
        "#{story}: #{tag} #{record.id || inspect(record[:text])} recorded at tree " <>
          "position #{element.index}, which is #{node_name(model, element.index)}"
      end

    duplicates ++ wrong_ids ++ wrong_kinds
  end

  # A container records its tag (`text_input` as `textinput`); an open dialog's content
  # is drawn as a `div` root of its own.
  defp same_kind?("div", :ui_dialog_content), do: true

  defp same_kind?(tag, type),
    do: String.replace(tag, "_", "") == String.replace(Atom.to_string(type), "_", "")

  defp node_name(model, index) do
    node = model.nodes[index]
    id = node.attrs[:id]
    if id, do: "#{node.type} ##{id}", else: "#{node.type}"
  end
end
