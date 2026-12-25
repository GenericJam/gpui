defmodule GPUI.Inspector.OSA11y.UIA do
  @moduledoc """
  The Windows reader of `GPUI.Inspector.OSA11y`: turns what UI Automation exposes for a
  window (`c:GPUI.Display.os_accessibility/2` reads its control view, the elements screen
  readers navigate) into the platform-neutral tree.

  A node's `role` is what Narrator and NVDA present: its control type, in the
  inspector's vocabulary (`Button` is `button`, `Edit` is `textbox`, `Text` is `text`).
  Its state comes from the control patterns (Toggle for `checked`, SelectionItem for
  `selected`, or for a radio button's `checked`, ExpandCollapse for `expanded`, Value and
  RangeValue for `value`), `live`
  from `LiveSetting`, `description` from `FullDescription`. The window's frame (its
  title bar and buttons, which the system draws) is left out.

  UI Automation has no control type for some roles: `equivalent_roles/0` lists them with
  the control type that stands in for each, so `GPUI.Inspector.OSA11y.diff/3` doesn't
  report them.
  """

  @roles %{
    "AppBar" => "toolbar",
    "Button" => "button",
    "Calendar" => "calendar",
    "CheckBox" => "checkbox",
    "ComboBox" => "combobox",
    "Custom" => "custom",
    "DataGrid" => "grid",
    "DataItem" => "dataitem",
    "Document" => "document",
    "Edit" => "textbox",
    "Group" => "group",
    "Header" => "header",
    "HeaderItem" => "columnheader",
    "Hyperlink" => "link",
    "Image" => "img",
    "List" => "list",
    "ListItem" => "listitem",
    "Menu" => "menu",
    "MenuBar" => "menubar",
    "MenuItem" => "menuitem",
    "Pane" => "pane",
    "ProgressBar" => "progress",
    "RadioButton" => "radio",
    "ScrollBar" => "scrollbar",
    "SemanticZoom" => "semanticzoom",
    "Separator" => "separator",
    "Slider" => "slider",
    "Spinner" => "spinbutton",
    "SplitButton" => "button",
    "StatusBar" => "status",
    "Tab" => "tablist",
    "TabItem" => "tab",
    "Table" => "table",
    "Text" => "text",
    "Thumb" => "thumb",
    "TitleBar" => "titlebar",
    "ToolBar" => "toolbar",
    "ToolTip" => "tooltip",
    "Tree" => "tree",
    "TreeItem" => "treeitem",
    "Window" => "dialog"
  }

  # Inspector roles UI Automation has no control type for, and the ones AccessKit gives
  # them (accesskit_windows' role mapping).
  @equivalent_roles %{
    "switch" => ["button"],
    "heading" => ["text"],
    "label" => ["text"],
    "alert" => ["text"],
    "image" => ["img"],
    "radiogroup" => ["group"],
    "listbox" => ["list"],
    "option" => ["listitem"],
    "row" => ["dataitem"],
    "cell" => ["dataitem"],
    "gridcell" => ["dataitem"],
    "tabpanel" => ["pane"],
    "scrollable" => ["pane"],
    "splitter" => ["separator"],
    "progressbar" => ["progress"],
    "menuitemcheckbox" => ["checkbox"],
    "menuitemradio" => ["radio"]
  }

  @doc "Inspector roles UI Automation has no control type for, with their stand-ins."
  @spec equivalent_roles() :: %{String.t() => [String.t()]}
  def equivalent_roles, do: @equivalent_roles

  @doc """
  The neutral tree (`t:GPUI.Inspector.OSA11y.tree/0`) of what
  `c:GPUI.Display.os_accessibility/2` read on Windows: `%{foreground:, nodes: [...]}`,
  the window's element first, each node with its `parent`'s position.
  """
  @spec tree(map()) :: GPUI.Inspector.OSA11y.tree()
  def tree(%{nodes: [window | elements]} = read) do
    children =
      elements
      |> Enum.with_index(1)
      |> Enum.group_by(fn {element, _index} -> element.parent end)

    %GPUI.Inspector.OSA11y.Tree{
      platform: "windows",
      api: "uia",
      api_name: "UI Automation",
      name: blank(window.name),
      nodes: window_children(0, children),
      focus:
        if(read.foreground,
          do: true,
          else:
            "UI Automation reports keyboard focus in the foreground window only, and this " <>
              "window isn't (headless, or another window is in front)"
        ),
      equivalent_roles: @equivalent_roles
    }
  end

  # The window's own children, without the title bar the system draws (with its system
  # menu and caption buttons), which is no part of the app's tree.
  defp window_children(index, children) do
    for {element, child} <- children[index] || [],
        element.control_type != "TitleBar",
        do: node(element, nodes(child, children))
  end

  defp nodes(index, children) do
    for {element, child} <- children[index] || [], do: node(element, nodes(child, children))
  end

  defp node(element, children) do
    %{
      role: Map.get(@roles, element.control_type, String.downcase(element.control_type)),
      name: blank(element.name),
      id: blank(element.automation_id),
      value: value(element),
      description: blank(element.full_description),
      checked: checked(element),
      selected: if(element.control_type != "RadioButton", do: element.selected || nil),
      expanded: if(element.expand in ["expanded", "partial"], do: true),
      focused: element.focused || nil,
      enabled: if(element.enabled, do: nil, else: false),
      live: if(element.live != "off", do: element.live),
      offscreen: element.offscreen || nil,
      native:
        %{
          control_type: element.control_type,
          localized_control_type: blank(element.localized_control_type),
          aria_role: blank(element.aria_role),
          class_name: blank(element.class_name),
          framework_id: blank(element.framework_id)
        }
        |> Map.reject(fn {_key, value} -> is_nil(value) end),
      rect: element.rect,
      children: children
    }
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  defp value(%{range_value: number}) when is_number(number), do: number
  defp value(%{value: value}), do: blank(value)

  # AccessKit exposes a radio's state through SelectionItem, not Toggle
  # (accesskit_windows' `is_toggle_pattern_supported`): selected is its checked state.
  defp checked(%{control_type: "RadioButton", selected: selected}) when is_boolean(selected),
    do: selected

  defp checked(%{toggle: "on"}), do: true
  defp checked(%{toggle: "off"}), do: false
  defp checked(%{toggle: "indeterminate"}), do: "mixed"
  defp checked(_element), do: nil

  defp blank(text) when text in [nil, ""], do: nil
  defp blank(text), do: text
end
