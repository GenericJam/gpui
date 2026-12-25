defmodule GPUI.Inspector.OSA11y.AX do
  @moduledoc """
  The macOS reader of `GPUI.Inspector.OSA11y`: turns what NSAccessibility exposes for a
  window (`c:GPUI.Display.os_accessibility/2` reads it in-process, the object graph
  AccessKit's adapter hands VoiceOver) into the platform-neutral tree.

  A node's `role` is what VoiceOver presents: its AX role, or the AX role with its
  subrole where the subrole changes it (`AXCheckBox` with `AXSwitch` is a `switch`,
  `AXGroup` with `AXApplicationStatus` a `status`), in the inspector's vocabulary. Its
  name is its label or title (static text: its value); `checked` is a checkbox's, switch's
  or radio button's value, `selected` a tab's value or `isAccessibilitySelected`,
  `description` its help. Elements VoiceOver passes over (`AXUnknown`: GPUI's generic
  containers) give way to their children, and static text without text is left out.
  Scroll containers use an exposed group: the pinned adapter maps `ScrollView` to
  `AXUnknown`, so GPUI uses that explicit fallback rather than losing the container.

  AccessKit's adapter (0.26) exposes neither `AXExpanded` nor `AXARIALive`, so `expanded`
  and `live` are never read here: VoiceOver hears live regions as announcements. AX gives
  some inspector roles the role of another: `equivalent_roles/0` lists them with the
  roles that stand in for each, so `GPUI.Inspector.OSA11y.diff/3` doesn't report them.
  """

  # AX roles VoiceOver presents by their role alone.
  @roles %{
    "AXButton" => "button",
    "AXCheckBox" => "checkbox",
    "AXRadioButton" => "radio",
    "AXRadioGroup" => "radiogroup",
    "AXTextField" => "textbox",
    "AXTextArea" => "textbox",
    "AXComboBox" => "combobox",
    "AXPopUpButton" => "combobox",
    "AXSlider" => "slider",
    "AXIncrementor" => "spinbutton",
    "AXStaticText" => "text",
    "AXImage" => "img",
    "AXLink" => "link",
    "AXList" => "list",
    "AXRow" => "row",
    "AXCell" => "cell",
    "AXTable" => "grid",
    "AXOutline" => "tree",
    "AXMenu" => "menu",
    "AXMenuItem" => "menuitem",
    "AXMenuBar" => "menubar",
    "AXTabGroup" => "tablist",
    "AXProgressIndicator" => "progress",
    "AXLevelIndicator" => "meter",
    "AXScrollBar" => "scrollbar",
    "AXSplitter" => "splitter",
    "AXToolbar" => "toolbar",
    "AXColorWell" => "button",
    "AXDateField" => "textbox",
    "AXTimeField" => "textbox",
    "AXHeading" => "heading",
    # AccessKit 0.26 names a heading's role "Heading", without the AX prefix.
    "Heading" => "heading",
    "AXWindow" => "dialog",
    "AXGroup" => "group"
  }

  # Subroles that change what VoiceOver calls the role.
  @subroles %{
    {"AXCheckBox", "AXSwitch"} => "switch",
    {"AXCheckBox", "AXToggle"} => "button",
    {"AXRadioButton", "AXTabButton"} => "tab",
    {"AXTextField", "AXSearchField"} => "searchbox",
    {"AXRow", "AXOutlineRow"} => "treeitem",
    {"AXGroup", "AXApplicationStatus"} => "status",
    {"AXGroup", "AXApplicationAlert"} => "alert",
    {"AXGroup", "AXApplicationLog"} => "log",
    {"AXGroup", "AXApplicationTimer"} => "timer",
    {"AXGroup", "AXApplicationMarquee"} => "marquee",
    {"AXGroup", "AXUserInterfaceTooltip"} => "tooltip",
    {"AXGroup", "AXTabPanel"} => "tabpanel",
    {"AXGroup", "AXDocument"} => "document",
    {"AXGroup", "AXDocumentArticle"} => "article",
    {"AXGroup", "AXLandmarkMain"} => "main",
    {"AXGroup", "AXLandmarkNavigation"} => "navigation",
    {"AXGroup", "AXLandmarkBanner"} => "banner",
    {"AXGroup", "AXLandmarkContentInfo"} => "contentinfo",
    {"AXGroup", "AXLandmarkComplementary"} => "complementary",
    {"AXGroup", "AXLandmarkSearch"} => "search",
    {"AXGroup", "AXLandmarkRegion"} => "region",
    {"AXGroup", "AXLandmarkForm"} => "form"
  }

  # Inspector roles AccessKit's adapter gives the AX role of another (accesskit_macos'
  # role mapping), with the roles that stand in for them.
  @equivalent_roles %{
    "image" => ["img"],
    "canvas" => ["img"],
    "label" => ["text"],
    "option" => ["text"],
    "listbox" => ["list"],
    "listitem" => ["group"],
    "paragraph" => ["group"],
    "menuitemcheckbox" => ["menuitem"],
    "menuitemradio" => ["menuitem"],
    "alertdialog" => ["dialog"],
    "table" => ["grid"],
    "treegrid" => ["grid"],
    "gridcell" => ["cell"],
    "columnheader" => ["cell"],
    "rowheader" => ["cell"],
    "footer" => ["contentinfo"],
    "header" => ["banner"],
    "searchbox" => ["textbox"],
    "progressbar" => ["progress"],
    "scrollable" => ["group"]
  }

  @checkable ~w(checkbox switch radio)
  @valued ~w(textbox searchbox combobox slider spinbutton progress meter)

  @doc "Inspector roles AX gives the role of another, with their stand-ins."
  @spec equivalent_roles() :: %{String.t() => [String.t()]}
  def equivalent_roles, do: @equivalent_roles

  @doc """
  The inspector's role for an AX role and subrole, as VoiceOver presents it; nil for an
  element VoiceOver passes over (`AXUnknown`).
  """
  @spec role(String.t() | nil, String.t() | nil) :: String.t() | nil
  def role(ax_role, ax_subrole), do: @subroles[{ax_role, ax_subrole}] || @roles[ax_role]

  @doc """
  The neutral tree (`t:GPUI.Inspector.OSA11y.tree/0`) of what
  `c:GPUI.Display.os_accessibility/2` read on macOS: `%{foreground:, nodes: [...]}`, the
  window's element first, each node with its `parent`'s position.
  """
  @spec tree(map()) :: GPUI.Inspector.OSA11y.tree()
  def tree(%{nodes: [window | elements]} = read) do
    children =
      elements
      |> Enum.with_index(1)
      |> Enum.group_by(fn {element, _index} -> element.parent end)

    %GPUI.Inspector.OSA11y.Tree{
      platform: "macos",
      api: "ax",
      api_name: "NSAccessibility",
      name: window.title,
      nodes: nodes(0, children),
      focus:
        if(read.foreground,
          do: true,
          else:
            "AX reports keyboard focus in the key window only, and this window isn't " <>
              "(headless, or another window is key)"
        ),
      equivalent_roles: @equivalent_roles
    }
  end

  defp nodes(index, children) do
    Enum.flat_map(children[index] || [], fn {element, child} ->
      inner = nodes(child, children)

      case role(element.role, element.subrole) do
        nil -> inner
        role -> node(element, role, inner)
      end
    end)
  end

  defp node(element, role, children) do
    {checked, selected} = states(role, element)

    node =
      %{
        role: role,
        name: name(element, role),
        id: element.identifier,
        value: value(role, element.value),
        description: element.help,
        checked: checked,
        selected: selected || nil,
        expanded: element.expanded,
        focused: element.focused || nil,
        enabled: if(element.enabled, do: nil, else: false),
        live: element.live,
        native:
          %{
            ax_role: element.role,
            ax_subrole: element.subrole,
            ax_role_description: element.role_description,
            ax_identifier: element.identifier
          }
          |> Map.reject(fn {_key, value} -> is_nil(value) end),
        rect: element.rect,
        children: children
      }
      |> Map.reject(fn {_key, value} -> value in [nil, []] end)

    # Static text without text says nothing.
    if role == "text" and not is_map_key(node, :name), do: children, else: [node]
  end

  # What VoiceOver reads as the name: the label or title, for static text its value, else
  # the placeholder of an empty field.
  defp name(element, role) do
    cond do
      element.label -> element.label
      element.title -> element.title
      role == "text" and is_binary(element.value) -> element.value
      true -> element.placeholder
    end
  end

  defp value(role, value) when role in @valued and not is_boolean(value) and value != "",
    do: value

  defp value(_role, _value), do: nil

  # A checkable control's state is its boolean value, a toggle button's too; a tab's value
  # is whether it is the selected one (macOS presents tabs as radio buttons).
  defp states(role, %{value: checked}) when role in @checkable and is_boolean(checked),
    do: {checked, nil}

  # A radio button without a boolean value says whether it is checked by being selected,
  # as UI Automation's SelectionItem does.
  defp states("radio", element), do: {element.selected == true, nil}
  defp states(role, element) when role in @checkable, do: {false, element.selected}
  defp states("tab", %{value: selected}) when is_boolean(selected), do: {nil, selected}

  defp states("button", %{value: pressed} = element) when is_boolean(pressed),
    do: {pressed, element.selected}

  defp states(_role, element), do: {nil, element.selected}
end
