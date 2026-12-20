defmodule GPUI.Inspector.OSA11yTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.OSA11y
  alias GPUI.Inspector.OSA11y.UIA

  # What UI Automation exposes for the controlled form example (trimmed), as
  # `c:GPUI.Display.os_accessibility/2` reads it: the window, its title bar (the system
  # draws it) and the form.
  defp uia_read(overrides \\ %{}) do
    window = element(nil, "Window", name: "Controlled Form")
    title_bar = element(0, "TitleBar", name: "Controlled Form", framework_id: "Win32")
    close = element(1, "Button", name: "Close", framework_id: "Win32")
    group = element(0, "Group")
    profile = element(3, "Text", name: "Profile")
    input = element(3, "Edit", name: "Display name", automation_id: "display-name", value: "Ada")

    switch =
      element(3, "Button",
        name: "Desktop notifications",
        automation_id: "notifications",
        aria_role: "switch",
        toggle: "on"
      )

    save = element(3, "Button", name: "Save", automation_id: "save")
    save_label = element(7, "Text", name: "Save")
    status = element(3, "Text", name: "Saved", live: "polite")

    Map.merge(
      %{
        platform: "windows",
        api: "uia",
        foreground: false,
        nodes: [window, title_bar, close, group, profile, input, switch, save, save_label, status]
      },
      overrides
    )
  end

  defp element(parent, control_type, fields \\ []) do
    Map.merge(
      %{
        parent: parent,
        control_type: control_type,
        localized_control_type: String.downcase(control_type),
        aria_role: "",
        name: "",
        automation_id: "",
        class_name: "",
        framework_id: "",
        help_text: "",
        full_description: "",
        enabled: true,
        focusable: false,
        focused: false,
        offscreen: false,
        live: "off",
        toggle: nil,
        selected: nil,
        expand: nil,
        value: nil,
        range_value: nil,
        rect: [0.0, 0.0, 10.0, 10.0]
      },
      Map.new(fields)
    )
  end

  # The inspector's nodes for the same window (`aria_snapshot format: :tree`).
  defp inspector_nodes do
    [
      %{role: "text", name: "Profile"},
      %{role: "textbox", name: "Display name", id: "display-name", value: "Ada"},
      %{role: "switch", name: "Desktop notifications", id: "notifications", checked: true},
      %{role: "button", name: "Save", id: "save"},
      %{role: "text", name: "Saved", live: "polite"}
    ]
  end

  defp os(read \\ uia_read()), do: OSA11y.read(read)

  defp kinds(differences), do: Enum.map(differences, & &1.kind)

  describe "the UI Automation reader" do
    test "presents control types in the inspector's roles, without the window's frame" do
      tree = os()

      assert %{platform: "windows", api: "uia", api_name: "UI Automation"} = tree
      assert tree.name == "Controlled Form"

      assert [%{role: "group", children: children}] = tree.nodes

      assert [
               %{role: "text", name: "Profile"},
               %{role: "textbox", name: "Display name", id: "display-name", value: "Ada"},
               %{
                 role: "button",
                 id: "notifications",
                 checked: true,
                 native: %{control_type: "Button", aria_role: "switch"}
               },
               %{role: "button", name: "Save", children: [%{role: "text", name: "Save"}]},
               %{role: "text", name: "Saved", live: "polite"}
             ] = children
    end

    test "reads states from the control patterns and keeps the platform's own role" do
      read =
        uia_read(%{
          nodes: [
            element(nil, "Window"),
            element(0, "CheckBox", name: "Agree", toggle: "indeterminate", enabled: false),
            element(0, "TreeItem", name: "Docs", expand: "expanded", selected: true),
            element(0, "Slider", name: "Volume", range_value: 40.0),
            element(0, "SemanticZoom", name: "Zoom", offscreen: true)
          ]
        })

      assert [
               %{role: "checkbox", checked: "mixed", enabled: false},
               %{role: "treeitem", expanded: true, selected: true},
               %{role: "slider", value: 40.0},
               %{role: "semanticzoom", offscreen: true, native: %{control_type: "SemanticZoom"}}
             ] = os(read).nodes
    end

    test "compares focus only in the foreground window" do
      assert os().focus =~ "foreground window only"
      assert os(uia_read(%{foreground: true})).focus == true
    end

    test "has no switch: a switch is a button with a toggle state" do
      assert UIA.equivalent_roles()["switch"] == ["button"]
    end
  end

  describe "diff/3" do
    test "finds nothing when the platform exposes what the inspector reads" do
      assert %{differences: [], compared: %{inspector: 5, os: 5, paired: 5}} =
               OSA11y.diff(inspector_nodes(), os())
    end

    test "reports a node the platform doesn't expose and one only it has" do
      nodes = inspector_nodes() ++ [%{role: "link", name: "Help", id: "help"}]
      read = uia_read()
      read = %{read | nodes: read.nodes ++ [element(3, "Image", name: "Logo")]}

      assert [
               %{kind: "missing", element: %{role: "link", name: "Help", id: "help"}} = missing,
               %{kind: "extra", element: %{role: "img", name: "Logo"}, inspector: nil}
             ] = OSA11y.diff(nodes, os(read)).differences

      assert missing.message == ~s(link "Help" #help: UI Automation doesn't expose it)
    end

    test "pairs nodes by id, then reports what differs" do
      nodes =
        List.replace_at(inspector_nodes(), 1, %{
          role: "combobox",
          name: "Full name",
          id: "display-name",
          value: "Grace",
          description: "As shown to others"
        })

      assert %{differences: differences} = OSA11y.diff(nodes, os())
      assert kinds(differences) == ~w(role name description value)

      assert %{
               element: %{id: "display-name"},
               inspector: "combobox",
               os: "textbox",
               message:
                 ~s(combobox "Full name" #display-name: UI Automation presents it as a textbox)
             } = hd(differences)
    end

    test "reports states and live settings that differ" do
      nodes =
        inspector_nodes()
        |> List.replace_at(2, %{
          role: "switch",
          name: "Desktop notifications",
          id: "notifications",
          checked: false
        })
        |> List.replace_at(3, %{role: "button", name: "Save", id: "save", enabled: false})
        |> List.replace_at(4, %{role: "text", name: "Saved", live: "assertive"})

      assert [
               %{
                 kind: "state",
                 element: %{id: "notifications"},
                 inspector: %{checked: false},
                 os: %{checked: true}
               },
               %{
                 kind: "state",
                 element: %{id: "save"},
                 inspector: %{enabled: false},
                 os: %{enabled: true}
               },
               %{kind: "live", inspector: "assertive", os: "polite"}
             ] = OSA11y.diff(nodes, os()).differences
    end

    test "compares a text field's value as text, a slider's as a number" do
      read =
        uia_read(%{
          nodes: [
            element(nil, "Window"),
            element(0, "Edit", name: "Code", automation_id: "code", value: "123"),
            element(0, "Slider", name: "Volume", automation_id: "volume", range_value: 40.0)
          ]
        })

      nodes = [
        %{role: "textbox", name: "Code", id: "code", value: "00123"},
        %{role: "slider", name: "Volume", id: "volume", value: "40"}
      ]

      assert [%{kind: "value", element: %{id: "code"}, inspector: "00123", os: "123"}] =
               OSA11y.diff(nodes, os(read)).differences
    end

    test "select values compare their displayed labels without accepting wrong labels or keys" do
      nodes = [
        %{
          role: "combobox",
          id: "device",
          name: "Scan with",
          value: "phone",
          options: [%{value: "phone", label: "My phone"}, %{value: "camera", label: "Webcam"}]
        }
      ]

      read = fn value ->
        os(
          uia_read(%{
            nodes: [
              element(nil, "Window"),
              element(0, "ComboBox", name: "Scan with", automation_id: "device", value: value)
            ]
          })
        )
      end

      assert %{differences: []} = OSA11y.diff(nodes, read.("My phone"))

      for {wrong, normalized} <- [{"phone", "phone"}, {"Webcam", "Webcam"}, {"", nil}] do
        assert [%{kind: "value", inspector: "My phone", os: ^normalized}] =
                 OSA11y.diff(nodes, read.(wrong)).differences
      end

      [editable] = nodes

      assert %{differences: []} =
               OSA11y.diff([%{editable | value: "Custom device"}], read.("Custom device"))

      assert [%{kind: "value", inspector: "00123", os: "123"}] =
               OSA11y.diff([%{editable | value: "00123"}], read.("123")).differences
    end

    test "reads a radio's checked state from SelectionItem, as AccessKit exposes it" do
      read =
        uia_read(%{
          nodes: [
            element(nil, "Window"),
            element(0, "Group", name: "Plan", automation_id: "plan"),
            element(1, "RadioButton", name: "Free", automation_id: "free", selected: true),
            element(1, "RadioButton", name: "Pro", automation_id: "pro", selected: false)
          ]
        })

      assert [%{role: "group", children: [free, pro]}] = os(read).nodes
      assert %{role: "radio", checked: true} = free
      assert %{role: "radio", checked: false} = pro
      refute Map.has_key?(free, :selected) or Map.has_key?(pro, :selected)

      nodes = [
        %{
          role: "radiogroup",
          name: "Plan",
          id: "plan",
          children: [
            %{role: "radio", name: "Free", id: "free", checked: true},
            %{role: "radio", name: "Pro", id: "pro", checked: false}
          ]
        }
      ]

      assert %{differences: []} = OSA11y.diff(nodes, os(read))

      [group] = nodes
      [free, pro] = group.children
      swapped = [%{group | children: [%{free | checked: false}, %{pro | checked: true}]}]

      assert [
               %{
                 kind: "state",
                 element: %{id: "free"},
                 inspector: %{checked: false},
                 os: %{checked: true}
               },
               %{
                 kind: "state",
                 element: %{id: "pro"},
                 inspector: %{checked: true},
                 os: %{checked: false}
               }
             ] = OSA11y.diff(swapped, os(read)).differences
    end

    test "reports a node read at another place" do
      [profile, input, switch, save, status] = inspector_nodes()

      # Of the two swapped nodes, the one outside the longest run read in the same order.
      assert [%{kind: "order", element: %{id: "notifications"}, inspector: 4, os: 3} = order] =
               OSA11y.diff([profile, input, save, switch, status], os()).differences

      assert order.message =~ "UI Automation reads it 3rd, the inspector 4th"
    end

    test "leaves out unnamed containers and text a named node already says" do
      nodes = [%{role: "group", children: inspector_nodes()}]
      assert %{differences: []} = OSA11y.diff(nodes, os())
    end

    test "anonymous scroll grouping pairs its controls, while identified missing panes remain gaps" do
      button = %{role: "button", name: "Save", id: "save"}
      nodes = [%{role: "scrollable", children: [button]}]

      read =
        uia_read(%{
          nodes: [
            element(nil, "Window"),
            element(0, "Pane"),
            element(1, "Button", automation_id: "save", name: "Save")
          ]
        })

      assert %{differences: []} = OSA11y.diff(nodes, os(read))
      [scroll] = nodes

      assert [%{kind: "missing", element: %{id: "panel"}}] =
               OSA11y.diff([Map.put(scroll, :id, "panel")], os(read)).differences
    end

    test "pairs nodes without ids by role and name in order, then by name" do
      nodes = [%{role: "heading", name: "Profile"} | tl(inspector_nodes())]
      assert %{differences: []} = OSA11y.diff(nodes, os())

      nodes = [%{role: "link", name: "Profile"} | tl(inspector_nodes())]

      assert [%{kind: "role", inspector: "link", os: "text"}] =
               OSA11y.diff(nodes, os()).differences
    end

    test "skips nodes the platform reports off screen" do
      read = uia_read()
      read = %{read | nodes: read.nodes ++ [element(3, "Button", name: "Later", offscreen: true)]}
      assert %{differences: []} = OSA11y.diff(inspector_nodes(), os(read))
    end

    test "off-screen live regions remain comparable through off-screen ancestors" do
      nodes = [%{role: "group", id: "announce", name: "Saved", live: "assertive"}]

      read =
        uia_read(%{
          nodes: [
            element(nil, "Window"),
            element(0, "Group", offscreen: true),
            element(1, "Group",
              automation_id: "announce",
              name: "Saved",
              offscreen: true,
              live: "assertive"
            ),
            element(1, "Button", name: "Not visible")
          ]
        })

      assert %{differences: [], compared: %{inspector: 1, os: 1, paired: 1}} =
               OSA11y.diff(nodes, os(read))

      assert [%{kind: "missing", element: %{id: "announce"}}] =
               OSA11y.diff(nodes, os(%{read | nodes: [hd(read.nodes)]})).differences

      wrong = %{read | nodes: List.update_at(read.nodes, 2, &%{&1 | name: "Failed"})}

      assert [%{kind: "name", inspector: "Saved", os: "Failed"}] =
               OSA11y.diff(nodes, os(wrong)).differences
    end

    test "compares keyboard focus when the platform reports it in the window" do
      focused =
        List.replace_at(inspector_nodes(), 3, %{
          role: "button",
          name: "Save",
          id: "save",
          focused: true
        })

      read = uia_read(%{foreground: true})

      assert [%{kind: "focus", element: %{id: "save"}, inspector: true, os: nil} = focus] =
               OSA11y.diff(focused, os(read)).differences

      assert focus.message =~ "UI Automation has keyboard focus on nothing in the window"

      read = %{read | nodes: List.update_at(read.nodes, 7, &%{&1 | focused: true})}
      assert %{differences: []} = OSA11y.diff(focused, os(read))
      assert %{differences: []} = OSA11y.diff(focused, os(uia_read()))
    end
  end

  test "report/3 outlines the platform's tree as aria_snapshot does, with the differences" do
    report = OSA11y.report(os(), tl(inspector_nodes()))
    assert report.snapshot =~ "- text: Saved\n"
    assert report.snapshot =~ ~s(- textbox "Display name" #display-name: Ada\n)
    assert report.snapshot =~ ~s(- button "Desktop notifications" #notifications [checked]\n)

    assert %{
             platform: "windows",
             api: "uia",
             window: "Controlled Form",
             counts: %{"extra" => 1},
             compared: %{inspector: 4, os: 5, paired: 4},
             focus: %{compared: false, reason: "UI Automation reports" <> _}
           } = report

    assert %{nodes: [%{role: "group"}]} = OSA11y.report(os(), [], format: :tree)
  end
end
