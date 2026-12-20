defmodule GPUI.Native.OSA11yMacOSE2ETest do
  # The controlled-form example started as an agent starts it (`GPUI_INSPECT=1`, in its
  # own OS process), its window's NSAccessibility tree read over the inspector endpoint
  # (`os_a11y`) and compared with aria_snapshot, visible and headless.
  use ExUnit.Case, async: false

  alias GPUI.TestSupport.Desktop.HeadlessProcess

  import HeadlessProcess, only: [request!: 2, request!: 3]

  @moduletag :e2e
  @moduletag :tmp_dir
  @moduletag timeout: 240_000
  @moduletag skip: not match?({:unix, :darwin}, :os.type()) && "NSAccessibility: macOS only"

  @example "apps/gpui/examples/getting_started/04_controlled_form.exs"

  # The form's text runs (its heading, the field's label and the status line) have no
  # accessibility node: GPUI exposes elements with an id and a role.
  @unexposed ["Profile", "Display name (required)", "Saved"]

  for headless <- [false, true] do
    @tag headless: headless
    test "AX has the form's controls with their roles, names, ids and states (headless: #{headless})",
         %{tmp_dir: tmp, headless: headless} do
      wire =
        HeadlessProcess.start!("Controlled Form", tmp, script: @example, headless: headless)

      request!(wire, "settle")
      nodes = os_nodes!(wire)

      assert %{
               "role" => "textbox",
               "name" => "Display name",
               "value" => "Ada Lovelace",
               "native" => %{"ax_role" => "AXTextField", "ax_identifier" => "display-name"},
               "rect" => [_x, _y, width, height]
             } = find!(nodes, "display-name")

      assert width > 0 and height > 0

      assert %{
               "role" => "switch",
               "name" => "Desktop notifications",
               "checked" => true,
               "native" => %{"ax_role" => "AXCheckBox", "ax_subrole" => "AXSwitch"}
             } = find!(nodes, "notifications")

      assert %{"role" => "button", "name" => "Save", "native" => %{"ax_role" => "AXButton"}} =
               find!(nodes, "save")

      # Against aria_snapshot: the controls agree; the text runs aren't exposed.
      report = request!(wire, "os_a11y")
      assert %{"platform" => "macos", "api" => "ax"} = report
      assert Enum.sort(missing(report)) == Enum.sort(@unexposed)
      assert report["counts"] == %{"missing" => length(@unexposed)}

      assert report["focus"]["compared"] == not headless

      # A click reaches the switch's AX value on the next frame.
      request!(wire, "click", %{"target" => "notifications"})

      assert %{"pass" => true} =
               request!(wire, "expect", %{"target" => %{"text" => "Unsaved"}, "visible" => true})

      assert %{"checked" => false} = find!(os_nodes!(wire), "notifications")

      request!(wire, "click", %{"target" => "notifications"})
      assert %{"checked" => true} = find!(os_nodes!(wire), "notifications")

      # AX reports keyboard focus only in the key window: a headless window never is one.
      request!(wire, "click", %{"target" => "display-name"})

      assert find!(os_nodes!(wire), "display-name")["focused"] ==
               if(headless, do: nil, else: true)
    end
  end

  defp os_nodes!(wire) do
    %{"nodes" => nodes} = request!(wire, "os_a11y", %{"format" => "tree"})
    nodes
  end

  defp missing(report),
    do:
      for(
        %{"kind" => "missing", "element" => %{"name" => name}} <- report["differences"],
        do: name
      )

  defp find!(nodes, id) do
    case Enum.find(flatten(nodes), &(&1["id"] == id)) do
      nil -> flunk("no ##{id} in the AX tree:\n#{inspect(nodes, pretty: true)}")
      node -> node
    end
  end

  defp flatten(nodes), do: Enum.flat_map(nodes, &[&1 | flatten(&1["children"] || [])])
end
