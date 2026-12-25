defmodule GPUI.Inspector.OSA11y.ATSPI do
  @moduledoc """
  The Linux reader of `GPUI.Inspector.OSA11y`: turns what AT-SPI exposes for a window
  (`c:GPUI.Display.os_accessibility/2` reads it over D-Bus, from the accessibility bus's
  registry down to the window's frame, as Orca does) into the platform-neutral tree.

  A node's `role` is what Orca presents: its AT-SPI role, in the inspector's vocabulary
  (`button` and `push button` are `button`, `entry` is `textbox`, `label` and `static`
  are `text`).
  Its state comes from its state set: `checked` from `checked` (`indeterminate` is
  `"mixed"`), or a toggle button's from `pressed`; `selected`, `expanded` and `focused`
  from the states of those names, and `enabled: false` from neither `enabled` nor
  `sensitive`. A text field's `value` is its Text interface's text, a slider's its Value
  interface's current value. `id` is its `AccessibleId`, `description` its description,
  and `live` the `live` or `container-live` attribute. The window's frame itself is left
  out, and so are unnamed panels and sections, GPUI's containers.

  AccessKit's adapter (accesskit_unix 0.21) exposes neither `expanded` nor live regions
  (Orca hears live regions as announcements), and its frame has extents only when the
  window's bounds were handed to it. AT-SPI gives some inspector roles the role of
  another: `equivalent_roles/0` lists them with the roles that stand in for each, so
  `GPUI.Inspector.OSA11y.diff/3` doesn't report them.
  """

  @roles %{
    "alert" => "alertdialog",
    "article" => "article",
    "block quote" => "blockquote",
    "button" => "button",
    "canvas" => "canvas",
    "caption" => "caption",
    "check box" => "checkbox",
    "check menu item" => "menuitemcheckbox",
    "column header" => "columnheader",
    "combo box" => "combobox",
    "comment" => "note",
    "date editor" => "textbox",
    "dialog" => "dialog",
    "document frame" => "document",
    "document web" => "document",
    "entry" => "textbox",
    "filler" => "generic",
    "footer" => "footer",
    "form" => "form",
    "frame" => "dialog",
    "grouping" => "group",
    "header" => "header",
    "heading" => "heading",
    "image" => "img",
    "label" => "text",
    "landmark" => "landmark",
    "level bar" => "meter",
    "link" => "link",
    "list" => "list",
    "list box" => "listbox",
    "list item" => "listitem",
    "log" => "log",
    "marquee" => "marquee",
    "math" => "math",
    "menu" => "menu",
    "menu bar" => "menubar",
    "menu item" => "menuitem",
    "notification" => "alert",
    "page tab" => "tab",
    "page tab list" => "tablist",
    "panel" => "group",
    "paragraph" => "paragraph",
    "password text" => "textbox",
    "progress bar" => "progress",
    "push button" => "button",
    "radio button" => "radio",
    "radio menu item" => "menuitemradio",
    "row header" => "rowheader",
    "scroll bar" => "scrollbar",
    "scroll pane" => "scrollpane",
    "section" => "generic",
    "separator" => "separator",
    "slider" => "slider",
    "spin button" => "spinbutton",
    "static" => "text",
    "status bar" => "status",
    "table" => "table",
    "table cell" => "cell",
    "table row" => "row",
    "text" => "text",
    "timer" => "timer",
    "title bar" => "titlebar",
    "toggle button" => "button",
    "tool bar" => "toolbar",
    "tool tip" => "tooltip",
    "tree" => "tree",
    "tree item" => "treeitem",
    "tree table" => "treegrid"
  }

  # Inspector roles AccessKit's adapter gives the AT-SPI role of another
  # (accesskit_atspi_common's role mapping), with the roles that stand in for them.
  @equivalent_roles %{
    "switch" => ["button"],
    "label" => ["text"],
    "image" => ["img"],
    "radiogroup" => ["group"],
    "option" => ["listitem"],
    "grid" => ["table"],
    "gridcell" => ["cell"],
    "tabpanel" => ["scrollpane"],
    "scrollable" => ["group"],
    "splitter" => ["separator"],
    "searchbox" => ["textbox"],
    "progressbar" => ["progress"],
    "main" => ["landmark"],
    "navigation" => ["landmark"],
    "banner" => ["landmark"],
    "contentinfo" => ["landmark"],
    "complementary" => ["landmark"],
    "region" => ["landmark"],
    "search" => ["landmark"]
  }

  @checkable ~w(checkbox radio menuitemcheckbox menuitemradio)
  @valued ~w(textbox searchbox combobox slider spinbutton progress meter)

  @doc "Inspector roles AT-SPI gives the role of another, with their stand-ins."
  @spec equivalent_roles() :: %{String.t() => [String.t()]}
  def equivalent_roles, do: @equivalent_roles

  @doc """
  The inspector's role for an AT-SPI role name (`"push button"`), as Orca presents it; a
  role without a counterpart is its name without spaces (`"description list"` is
  `"descriptionlist"`).
  """
  @spec role(String.t()) :: String.t()
  def role(atspi_role), do: @roles[atspi_role] || String.replace(atspi_role, " ", "")

  @doc """
  The neutral tree (`t:GPUI.Inspector.OSA11y.tree/0`) of what
  `c:GPUI.Display.os_accessibility/2` read on Linux: `%{foreground:, nodes: [...]}`, the
  window's frame first, each node with its `parent`'s position.
  """
  @spec tree(map()) :: GPUI.Inspector.OSA11y.tree()
  def tree(%{nodes: [frame | objects]} = read) do
    children =
      objects
      |> Enum.with_index(1)
      |> Enum.group_by(fn {object, _index} -> object.parent end)

    %GPUI.Inspector.OSA11y.Tree{
      platform: "linux",
      api: "atspi",
      api_name: "AT-SPI",
      name: blank(frame.name),
      nodes: nodes(0, children),
      focus:
        if(read.foreground,
          do: true,
          else:
            "AT-SPI reports keyboard focus in the active window only, and this window " <>
              "isn't (headless, or another window has the focus)"
        ),
      equivalent_roles: @equivalent_roles
    }
  end

  defp nodes(index, children) do
    Enum.flat_map(children[index] || [], fn {object, child} ->
      node(object, nodes(child, children))
    end)
  end

  defp node(object, children) do
    role = role(object.role)
    states = MapSet.new(object.states)
    {checked, selected} = states(role, object.role, states)

    node =
      %{
        role: role,
        name: name(object, role),
        id: blank(object.accessible_id),
        value: value(role, object),
        description: blank(object.description),
        checked: checked,
        selected: selected || nil,
        expanded: if("expanded" in states, do: true),
        focused: if("focused" in states, do: true),
        enabled: if("enabled" in states or "sensitive" in states, do: nil, else: false),
        live: live(object.attributes),
        native:
          %{atspi_role: object.role, localized_role: blank(object.localized_role)}
          |> Map.reject(fn {_key, value} -> is_nil(value) end),
        rect: object.rect,
        children: children
      }
      |> Map.reject(fn {_key, value} -> value in [nil, []] end)

    # Text without text says nothing.
    if role == "text" and not is_map_key(node, :name), do: children, else: [node]
  end

  # What Orca reads as the name: the name, for text its text.
  defp name(object, "text"), do: blank(object.name) || blank(object.text)
  defp name(object, _role), do: blank(object.name)

  defp value(role, %{value: number})
       when role in ~w(slider spinbutton progress meter) and is_number(number),
       do: number

  defp value(role, %{text: text}) when role in @valued, do: blank(text)
  defp value(_role, _object), do: nil

  # A checkable control has `checked` or not (`indeterminate` for mixed); a toggle button
  # (a switch, or a button with a pressed state) has `pressed` or not. A radio button
  # AccessKit gives no checkable state says it is checked by being selected.
  defp states(role, atspi_role, states) do
    cond do
      atspi_role == "toggle button" ->
        {toggled(states, "pressed"), nil}

      role == "radio" and "checkable" not in states ->
        {"selected" in states, nil}

      role in @checkable ->
        {toggled(states, "checked"), nil}

      true ->
        {nil, "selected" in states}
    end
  end

  defp toggled(states, on) do
    cond do
      "indeterminate" in states -> "mixed"
      on in states -> true
      true -> false
    end
  end

  defp live(attributes) do
    case attributes["live"] || attributes["container-live"] do
      live when live in ["polite", "assertive"] -> live
      _off -> nil
    end
  end

  defp blank(text) when text in [nil, ""], do: nil
  defp blank(text), do: text
end
