defmodule GPUI.Inspector.OSA11y.ATSPITest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.OSA11y
  alias GPUI.Inspector.OSA11y.ATSPI

  # What AT-SPI exposes for the controlled form example, as
  # `c:GPUI.Display.os_accessibility/2` reads it over D-Bus: the frame first, each node
  # with its parent's position.
  defp atspi_read(overrides \\ %{}) do
    frame = object(nil, "frame", name: "Controlled Form")
    panel = object(0, "panel")
    heading = object(1, "heading", name: "Profile")
    input = object(1, "entry", name: "Display name", accessible_id: "display-name", text: "Ada")

    switch =
      object(1, "toggle button",
        name: "Desktop notifications",
        accessible_id: "notifications",
        states: ["enabled", "sensitive", "pressed"]
      )

    save = object(1, "button", name: "Save", accessible_id: "save")
    status = object(1, "status bar", name: "Saved", attributes: %{"live" => "polite"})

    Map.merge(
      %{
        platform: "linux",
        api: "atspi",
        foreground: false,
        nodes: [frame, panel, heading, input, switch, save, status]
      },
      overrides
    )
  end

  defp object(parent, role, fields \\ []) do
    Map.merge(
      %{
        parent: parent,
        role: role,
        localized_role: role,
        name: "",
        description: "",
        accessible_id: "",
        states: ["enabled", "sensitive"],
        attributes: %{},
        text: nil,
        value: nil,
        rect: [0.0, 0.0, 10.0, 10.0]
      },
      Map.new(fields)
    )
  end

  defp inspector_nodes do
    [
      %{role: "heading", name: "Profile"},
      %{role: "textbox", name: "Display name", id: "display-name", value: "Ada"},
      %{role: "switch", name: "Desktop notifications", id: "notifications", checked: true},
      %{role: "button", name: "Save", id: "save"},
      %{role: "status", name: "Saved", live: "polite"}
    ]
  end

  defp os(read \\ atspi_read()), do: OSA11y.read(read)

  describe "the AT-SPI reader" do
    test "presents AT-SPI roles in the inspector's vocabulary, without the frame" do
      tree = os()

      assert %{platform: "linux", api: "atspi", api_name: "AT-SPI"} = tree
      assert tree.name == "Controlled Form"
      assert [%{role: "group", children: children}] = tree.nodes

      assert [
               %{role: "heading", name: "Profile"},
               %{role: "textbox", name: "Display name", id: "display-name", value: "Ada"},
               %{
                 role: "button",
                 name: "Desktop notifications",
                 id: "notifications",
                 checked: true,
                 native: %{atspi_role: "toggle button", localized_role: "toggle button"}
               },
               %{role: "button", name: "Save", id: "save"},
               %{role: "status", name: "Saved", live: "polite"}
             ] = children
    end

    test "maps states, numeric values, text values, descriptions, live and fallbacks" do
      read =
        atspi_read(%{
          nodes: [
            object(nil, "frame"),
            object(0, "check box",
              name: "Agree",
              states: ["checkable", "indeterminate"],
              description: "Terms of service"
            ),
            object(0, "toggle button",
              name: "Mute",
              states: ["enabled", "sensitive"]
            ),
            object(0, "tree item",
              name: "Docs",
              states: ["enabled", "sensitive", "expanded", "selected", "focused"]
            ),
            object(0, "slider", name: "Volume", value: 40.0),
            object(0, "level bar", name: "Battery", value: 0.0),
            object(0, "entry", name: "Search", text: "grace"),
            object(0, "static", text: "From text interface"),
            object(0, "static", name: "", text: ""),
            object(0, "label",
              name: "Field label",
              attributes: %{"container-live" => "assertive"}
            ),
            object(0, "description list", name: "Terms")
          ]
        })

      assert [
               %{
                 role: "checkbox",
                 checked: "mixed",
                 enabled: false,
                 description: "Terms of service"
               },
               %{role: "button", name: "Mute", checked: false},
               %{role: "treeitem", expanded: true, selected: true, focused: true},
               %{role: "slider", value: 40.0},
               %{role: "meter", value: +0.0},
               %{role: "textbox", name: "Search", value: "grace"},
               %{role: "text", name: "From text interface"},
               %{role: "text", name: "Field label", live: "assertive"},
               %{role: "descriptionlist", native: %{atspi_role: "description list"}}
             ] = os(read).nodes
    end

    test "maps button, push button, grouping, title bar and equivalent roles" do
      assert ATSPI.role("button") == "button"
      assert ATSPI.role("push button") == "button"
      assert ATSPI.role("grouping") == "group"
      assert ATSPI.role("title bar") == "titlebar"
      assert ATSPI.role("entry") == "textbox"
      assert ATSPI.role("label") == "text"
      assert ATSPI.role("static") == "text"
      assert ATSPI.equivalent_roles()["switch"] == ["button"]
      assert ATSPI.equivalent_roles()["radiogroup"] == ["group"]
      assert ATSPI.equivalent_roles()["main"] == ["landmark"]
    end

    test "reads radio checked state from checked when checkable, else selected" do
      read =
        atspi_read(%{
          nodes: [
            object(nil, "frame"),
            object(0, "panel", name: "Plan", accessible_id: "plan"),
            object(1, "radio button",
              name: "Free",
              accessible_id: "free",
              states: ["enabled", "sensitive", "checkable", "checked"]
            ),
            object(1, "radio button",
              name: "Pro",
              accessible_id: "pro",
              states: ["enabled", "sensitive", "selected"]
            ),
            object(1, "radio button",
              name: "Team",
              accessible_id: "team",
              states: ["enabled", "sensitive"]
            )
          ]
        })

      assert [%{role: "group", children: [free, pro, team]}] = os(read).nodes
      assert %{role: "radio", checked: true} = free
      assert %{role: "radio", checked: true} = pro
      assert %{role: "radio", checked: false} = team
      refute Map.has_key?(free, :selected)
      refute Map.has_key?(pro, :selected)
      refute Map.has_key?(team, :selected)
    end

    test "compares focus only when the frame is active" do
      assert os().focus =~ "active window only"
      assert os(atspi_read(%{foreground: true})).focus == true
    end
  end

  describe "diff/3 with AT-SPI" do
    test "finds nothing when AT-SPI exposes what the inspector reads" do
      assert %{differences: [], compared: %{inspector: 5, os: 5, paired: 5}} =
               OSA11y.diff(inspector_nodes(), os())
    end

    test "reports missing nodes and differences using the AT-SPI API name" do
      nodes = inspector_nodes() ++ [%{role: "link", name: "Help", id: "help"}]
      read = atspi_read()

      read = %{
        read
        | nodes:
            List.replace_at(
              read.nodes,
              4,
              object(1, "toggle button",
                name: "Desktop notifications",
                accessible_id: "notifications",
                states: ["enabled", "sensitive"]
              )
            )
      }

      assert [
               %{kind: "missing", element: %{id: "help"}} = missing,
               %{
                 kind: "state",
                 element: %{id: "notifications"},
                 inspector: %{checked: true},
                 os: %{checked: false}
               } = state
             ] = OSA11y.diff(nodes, os(read)).differences

      assert missing.message == ~s(link "Help" #help: AT-SPI doesn't expose it)
      assert state.message =~ "AT-SPI gives its state as checked false"
    end
  end

  test "report/3 formats the AT-SPI tree outline and metadata" do
    report = OSA11y.report(os(), inspector_nodes())

    assert report.snapshot =~ ~s(- textbox "Display name" #display-name: Ada\n)
    assert report.snapshot =~ ~s(- button "Desktop notifications" #notifications [checked]\n)

    assert %{
             platform: "linux",
             api: "atspi",
             window: "Controlled Form",
             counts: %{},
             compared: %{inspector: 5, os: 5, paired: 5},
             focus: %{compared: false, reason: "AT-SPI reports" <> _}
           } = report
  end
end
