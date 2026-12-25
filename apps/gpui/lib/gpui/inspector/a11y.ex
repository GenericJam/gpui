defmodule GPUI.Inspector.A11y do
  @moduledoc """
  The accessibility checks behind `GPUI.Inspector.a11y_audit/2` and
  `GPUI.Inspector.tab_order/2`: rules over the window's layout model (roles, names,
  states and styles), the keyboard focus order a Tab walk found, and WCAG contrast.

  Each finding is a map with the `rule` id, its `severity` (`"error"` or `"warning"`), the
  `element` (`id`, `role`, `name`, `tag`, `rect` `[x, y, width, height]` in window
  points), a `message` saying what is wrong and `fix` saying how to fix it. Contrast
  findings also carry the `ratio`, the `required` ratio, the `foreground` and
  `background` colors (`#rrggbb`) and their `source`: `"style"` when they come from the
  resolved styles the native layout records (every build), `"pixels"` when they were
  measured in a capture of the window (development builds) because the styles can't
  tell: text over an image, a gradient, a component that paints its own background, or
  over no background at all.

  The rules (`rules/0`):

    * `name` (WCAG 4.1.2, error) - an element that handles clicks or focus, or has an
      interactive role, has an accessible name;
    * `label` (1.3.1, error; a warning when named only by its placeholder) - a text
      input, select or slider has a label;
    * `alt` (1.1.1, error) - an image has a text alternative (`alt` or `label`), unless
      it is decorative (`alt=""`) or inside a named control, whose name says what it
      does;
    * `role` (4.1.2, error) - an element that handles clicks has an interactive role, so
      screen readers present it and Tab reaches it;
    * `state` (4.1.2, error) - a checkbox, switch or radio carries its checked state, a
      slider or progress bar its value, a tab its selected state;
    * `duplicate_id` (4.1.1, error) - element ids are unique in the window;
    * `keyboard` (2.1.1, error) - every enabled control that takes focus is reachable
      with Tab (a radio group's radios from its one Tab stop, with the arrow keys);
    * `focus_trap` (2.1.2, error) - Tab moves on from every stop and comes back to the
      first;
    * `focus_hidden` (2.4.7, error) - every Tab stop is visible in the window;
    * `focus_order` (2.4.3, warning) - Shift+Tab visits the stops in reverse, focus never
      goes nowhere, each control is one stop and every stop can be identified (has an
      id);
    * `contrast` (1.4.3, error) - text contrast is at least 4.5:1, or 3:1 for large text
      (24 points, or 18.66 bold).
  """

  alias GPUI.Inspector.Model

  @rules [
    %{id: "name", severity: "error", wcag: "4.1.2"},
    %{id: "label", severity: "error", wcag: "1.3.1"},
    %{id: "alt", severity: "error", wcag: "1.1.1"},
    %{id: "role", severity: "error", wcag: "4.1.2"},
    %{id: "state", severity: "error", wcag: "4.1.2"},
    %{id: "duplicate_id", severity: "error", wcag: "4.1.1"},
    %{id: "keyboard", severity: "error", wcag: "2.1.1"},
    %{id: "focus_trap", severity: "error", wcag: "2.1.2"},
    %{id: "focus_hidden", severity: "error", wcag: "2.4.7"},
    %{id: "focus_order", severity: "warning", wcag: "2.4.3"},
    %{id: "contrast", severity: "error", wcag: "1.4.3"}
  ]
  @rule_ids Enum.map(@rules, & &1.id)
  @keyboard_rules ~w(keyboard focus_trap focus_hidden focus_order)
  # Presses on one element before Tab counts as trapped there.
  @trap_presses 3

  @interactive_roles ~w(button link checkbox radio switch textbox combobox slider tab
                        menuitem menuitemcheckbox option treeitem splitter)
  @input_roles ~w(textbox combobox slider)
  @checkable_roles ~w(checkbox switch radio menuitemcheckbox)
  @value_roles ~w(slider progress progressbar progressindicator splitter)
  # Controls drawn by a component: it paints its own background and label.
  @component_tags ~w(ui_button ui_checkbox ui_switch ui_select ui_combobox ui_input)

  @typedoc "A rule's id."
  @type rule :: String.t()

  @typedoc "One finding (see the module documentation)."
  @type finding :: %{
          required(:rule) => rule(),
          required(:severity) => String.t(),
          required(:element) => map(),
          required(:message) => String.t(),
          required(:fix) => String.t(),
          optional(atom()) => term()
        }

  @doc "The rules: `id`, default `severity` and the WCAG success criterion each checks."
  @spec rules() :: [%{id: rule(), severity: String.t(), wcag: String.t()}]
  def rules, do: @rules

  @doc """
  The rule ids to run: all, or `only` (a list of ids) without `exclude`. Raises on an
  unknown id.
  """
  @spec select_rules([rule() | atom()] | nil, [rule() | atom()] | nil) :: [rule()]
  def select_rules(only, exclude) do
    only = if only in [nil, []], do: @rule_ids, else: Enum.map(only, &rule_id!/1)
    only -- Enum.map(exclude || [], &rule_id!/1)
  end

  defp rule_id!(rule) do
    rule = to_string(rule)

    if rule in @rule_ids,
      do: rule,
      else:
        raise(
          ArgumentError,
          "unknown rule #{inspect(rule)}; rules: #{Enum.join(@rule_ids, ", ")}"
        )
  end

  @doc "Whether any of `rules` needs a Tab walk."
  @spec keyboard?([rule()]) :: boolean()
  def keyboard?(rules), do: Enum.any?(rules, &(&1 in @keyboard_rules))

  ## The audit

  @doc """
  Runs `rules` over `model`, the inspector's element model. Options:

    * `:within` - the element (from `model`) to limit findings to;
    * `:tab_order` - a `tab_report/3` for the keyboard rules (skipped without one);
    * `:image` - a function returning `{:ok, %{image: GPUI.Inspector.PNG.image(), scale:
      number}}` or `{:error, reason}`, a capture of the window to measure contrast in
      where styles can't tell; called at most once, only when needed.

  Returns `%{findings: [...], counts: %{"error" => n, "warning" => n}, rules: rules,
  contrast: %{style: n, pixels: n, unchecked: [...]}}`.

  With a modal dialog open, the page behind it is inert and drawn dimmed under the
  dialog's overlay: contrast is measured only in the dialog (and an open popup menu over
  it), `contrast.behind_modal` counts the text left out and `modal` names the dialog
  (`id`, `title`). The other rules still look at the whole window.
  """
  @spec audit(map(), [rule()], keyword()) :: map()
  def audit(model, rules, opts \\ []) do
    scope = scoped(model, opts[:within])
    modal = modal(model)
    {shown, behind} = Enum.split_with(scope, &(modal == nil or above_modal?(&1, modal)))
    {contrast, measured} = contrast_findings(model, shown, rules, opts[:image])

    findings =
      [
        element_findings(model, scope, rules),
        duplicate_findings(model, opts[:within], rules),
        keyboard_findings(model, scope, opts[:tab_order], rules),
        contrast
      ]
      |> Enum.concat()
      |> Enum.sort_by(fn %{severity: severity, element: %{rect: [x, y | _]}} ->
        {severity != "error", y, x}
      end)

    %{
      findings: findings,
      counts:
        Map.merge(%{"error" => 0, "warning" => 0}, Enum.frequencies_by(findings, & &1.severity)),
      rules: rules,
      contrast: measured
    }
    |> behind_modal(modal, Enum.count(behind, &contrast_subject?/1), rules)
  end

  defp behind_modal(audit, nil, _behind, _rules), do: audit

  defp behind_modal(audit, modal, behind, rules) do
    audit = Map.put(audit, :modal, Map.take(modal, [:id, :title]))

    if "contrast" in rules,
      do: put_in(audit, [:contrast, :behind_modal], behind),
      else: audit
  end

  # In the topmost open dialog, or in a popup menu drawn over everything.
  defp above_modal?(element, modal),
    do:
      modal.index in [element.index | element.ancestors] or
        element[:type] in [:popup_menu, :popup_menu_item]

  defp scoped(model, nil), do: model.elements
  defp scoped(model, root), do: Enum.filter(model.elements, &Model.inside?(&1, root))

  defp element_findings(model, elements, rules) do
    named_controls =
      for element <- model.elements,
          element.role in @interactive_roles,
          not blank?(element.name),
          into: MapSet.new(),
          do: element.index

    checks = [
      {"name", &name_finding/1},
      {"label", &label_finding/1},
      {"alt", &alt_finding(&1, named_controls)},
      {"role", &role_finding/1},
      {"state", &state_finding/1}
    ]

    for element <- elements,
        presented?(element),
        {rule, check} <- checks,
        rule in rules,
        finding = check.(element),
        do: finding
  end

  # Laid out with a size: on screen or scrolled out of it, a screen reader reads it.
  defp presented?(element), do: element.width > 0 and element.height > 0

  defp interactive?(element) do
    element.role in @interactive_roles or
      Enum.any?(element.features, &(&1 in ~w(click focus))) or element.editable == true
  end

  defp blank?(text), do: text in [nil, ""] or String.trim(to_string(text)) == ""

  # Tabs has no label prop; each tab carries its own name.
  defp name_finding(%{type: :ui_tabs}), do: nil

  defp name_finding(element) do
    if interactive?(element) and element.role not in @input_roles and blank?(element.name) do
      finding("name", element, "#{what(element)} has no accessible name",
        fix:
          "give it visible text or an accessibility_label (an icon-only button needs a label " <>
            "saying what it does)"
      )
    end
  end

  defp label_finding(%{role: role} = element) when role in @input_roles do
    placeholder = element.attrs[:placeholder]

    labelled =
      element.attrs[:accessibility_label] || element.attrs[:label] || element.attrs[:title]

    cond do
      not blank?(labelled) ->
        nil

      not blank?(element.label) and element.label != placeholder ->
        nil

      blank?(element.name) ->
        finding("label", element, "#{what(element)} has no label",
          fix: "give it a label (label= on a component, accessibility_label= on an input)"
        )

      true ->
        finding(
          "label",
          element,
          "#{what(element)} is labelled only by its placeholder #{inspect(placeholder)}, which " <>
            "disappears as soon as something is typed",
          severity: "warning",
          fix: "give it a label (label= or accessibility_label=) as well as the placeholder"
        )
    end
  end

  defp label_finding(_element), do: nil

  # A decorative image (`alt=""`) has no role. An icon inside a named button or other
  # control is part of it: the control's name is the text alternative.
  defp alt_finding(element, named_controls) do
    if element.role in ~w(img image) and blank?(element.name) and
         not Enum.any?(element.ancestors, &MapSet.member?(named_controls, &1)) do
      finding("alt", element, "#{what(element)} has no text alternative",
        fix: ~s(give the image alt="..." saying what it shows, or alt="" if it is decorative)
      )
    end
  end

  # A click handler without a role reads as a button to the inspector, but the native
  # tree presents a plain group that Tab doesn't reach.
  defp role_finding(element) do
    if "click" in element.features and element.type in [:div, :span, :item, :list, :text] and
         is_nil(element.attrs[:accessibility_role]) do
      finding(
        "role",
        element,
        "#{what(element)} handles clicks but has no role: screen readers present it as a " <>
          "plain group and Tab doesn't reach it",
        fix:
          ~s(use a button component, or give it accessibility_role="button" \(link, ) <>
            ~s(checkbox, ...\) and an id so it is a Tab stop answering Enter and Space)
      )
    end
  end

  @state_components [:ui_checkbox, :ui_switch, :ui_slider, :ui_tabs, :ui_progress]

  # Components carry their own state; generic elements say it with attributes.
  defp state_finding(%{type: type}) when type in @state_components, do: nil

  defp state_finding(%{role: role, attrs: attrs} = element) do
    cond do
      role in @checkable_roles and not has_any?(attrs, [:accessibility_checked, :checked]) ->
        finding("state", element, "#{what(element)} has no checked state",
          fix: "set accessibility_checked={true | false | :mixed} from the app's state"
        )

      role in @value_roles and blank?(attrs[:accessibility_value]) and blank?(attrs[:value]) ->
        finding("state", element, "#{what(element)} has no value",
          fix: "set accessibility_value to the value it shows (e.g. \"40%\")"
        )

      role == "tab" and not has_any?(attrs, [:accessibility_selected, :selected]) ->
        finding("state", element, "#{what(element)} doesn't say whether it is selected",
          fix: "set accessibility_selected on every tab, true on the current one"
        )

      true ->
        nil
    end
  end

  defp has_any?(attrs, keys), do: Enum.any?(keys, &Map.has_key?(attrs, &1))

  defp duplicate_findings(model, within, rules) do
    if "duplicate_id" in rules do
      nodes =
        for {index, %{attrs: %{id: id}} = node} <- model.nodes,
            is_binary(id),
            is_nil(within) or within.index == index or within.index in node.ancestors,
            do: {id, index}

      by_index = Map.new(model.elements, &{&1.index, &1})

      for {id, [_, _ | _] = indices} <- Enum.group_by(nodes, &elem(&1, 0), &elem(&1, 1)) do
        element = Enum.find_value(Enum.sort(indices), &by_index[&1]) || %{id: id}

        finding(
          "duplicate_id",
          element,
          "the id #{inspect(id)} is used by #{length(indices)} elements",
          fix:
            "give each element its own id: targets, focus and the native accessibility tree " <>
              "find elements by it"
        )
      end
    else
      []
    end
  end

  ## Keyboard

  defp keyboard_findings(_model, _elements, nil, _rules), do: []

  defp keyboard_findings(model, elements, report, rules) do
    in_scope = MapSet.new(elements, &stop_key/1)

    problems =
      for problem <- report.problems,
          rule = problem_rule(problem.kind),
          rule in rules,
          problem[:element] == nil or MapSet.member?(in_scope, stop_key(problem.element)),
          do: problem_finding(rule, problem)

    reached = MapSet.new(report.stops, &stop_key/1)

    # A radio group is one Tab stop; the arrow keys reach its other radios from there.
    reached_groups =
      for element <- model.elements,
          MapSet.member?(reached, stop_key(element)),
          group = radio_group(model, element),
          into: MapSet.new(),
          do: group

    # Behind an open modal the page is inert: only the dialog's controls should be reached.
    elements =
      case report[:modal] do
        nil -> elements
        _modal -> Enum.filter(elements, &Model.in_dialog?(model, &1))
      end

    unreachable =
      if "keyboard" in rules and report.complete do
        for element <- elements,
            focusable?(element),
            not MapSet.member?(reached, stop_key(element)),
            not MapSet.member?(reached_groups, radio_group(model, element)),
            do:
              finding(
                "keyboard",
                element,
                "#{what(element)} takes focus but Tab never reaches it",
                fix:
                  "make it a Tab stop (an id and an interactive role, or a focus handler); " <>
                    "an element that should not take focus shouldn't handle it"
              )
      else
        []
      end

    problems ++ unreachable
  end

  defp focusable?(element) do
    element.enabled and element.visible and
      ("focus" in element.features or element.editable == true)
  end

  # The radio group `element` is in, as the native renderer makes one (`radio_group.rs`): a
  # radio with an id and a click handler belongs to its nearest `group`-role ancestor, unless
  # a radio comes between them. `nil` for anything else.
  defp radio_group(model, %{role: "radio", id: id} = element) when is_binary(id) do
    if "click" in element.features do
      Enum.reduce_while(element.ancestors, nil, fn index, nil ->
        case model.nodes[index] && model.nodes[index].attrs[:accessibility_role] do
          nil -> {:cont, nil}
          role -> radio_group_step(role |> to_string() |> String.downcase(), index)
        end
      end)
    end
  end

  defp radio_group(_model, _element), do: nil

  defp radio_group_step("group", index), do: {:halt, index}
  defp radio_group_step("radio", _index), do: {:halt, nil}
  defp radio_group_step(_role, _index), do: {:cont, nil}

  defp problem_rule(kind) when kind in ["trap", "incomplete"], do: "focus_trap"
  defp problem_rule("hidden"), do: "focus_hidden"

  defp problem_rule(kind) when kind in ["lost", "unidentified", "reverse", "double"],
    do: "focus_order"

  defp problem_finding(rule, problem) do
    element = problem[:element] || %{}
    severity = if rule == "focus_order", do: "warning", else: "error"

    %{
      rule: rule,
      severity: severity,
      element:
        Map.take(element, [:id, :role, :name, :tag, :rect]) |> Map.put_new(:rect, [0, 0, 0, 0]),
      message: problem.message,
      fix: problem_fix(problem.kind)
    }
  end

  defp problem_fix("trap"),
    do:
      "let Tab and Shift+Tab through: don't bind them in that element, or move focus on " <>
        "from the handler"

  defp problem_fix("incomplete"),
    do: "check for elements that take focus on their own or bind Tab"

  defp problem_fix("hidden"),
    do:
      "don't make hidden or zero-size elements focusable; take them out of the Tab order " <>
        "while they aren't shown (scroll focused content into view)"

  defp problem_fix("lost"), do: "keep a Tab stop after the last one, or let Tab wrap"

  defp problem_fix("unidentified"),
    do: "give the control a stable id; a control's inner part shouldn't be a Tab stop of its own"

  defp problem_fix("double"),
    do: "make the control one Tab stop: its inner parts shouldn't take focus on their own"

  defp problem_fix("reverse"),
    do: "don't bind Tab or Shift+Tab to custom focus moves that disagree"

  ## Outline

  @doc """
  Accessibility nodes (`role`, `name`, `id`, state, `value`, `children`) as the YAML-like
  outline `aria_snapshot` gives, one line per node:

      - button "Save" #save [disabled]
      - textbox "Title" #title: Invoice
  """
  @spec outline([map()]) :: String.t()
  def outline(nodes), do: IO.iodata_to_binary(Enum.map(nodes, &outline(&1, 0)))

  # A text run drawn cut short reads in full, marked as more than shows.
  defp outline(%{role: "text", name: name, truncated: true}, depth),
    do: [indent(depth), "- text [truncated]: ", name, "\n"]

  defp outline(%{role: "text", name: name}, depth),
    do: [indent(depth), "- text: ", name, "\n"]

  defp outline(node, depth) do
    name = if node[:name], do: " #{inspect(node.name)}", else: ""
    id = if node[:id], do: " ##{node.id}", else: ""

    flags =
      for {key, value} <- [
            checked: node[:checked],
            selected: node[:selected],
            expanded: node[:expanded],
            modal: node[:modal],
            focused: node[:focused],
            live: node[:live],
            disabled: node[:enabled] == false
          ],
          value not in [nil, false],
          do: if(value == true, do: "#{key}", else: "#{key}=#{value}")

    flags = if flags == [], do: "", else: " [#{Enum.join(flags, ", ")}]"
    value = if node[:value] in [nil, ""], do: "", else: ": #{node.value}"
    children = node[:children] || []
    head = [indent(depth), "- ", node.role, name, id, flags, value]

    if children == [],
      do: [head, "\n"],
      else: [head, ":\n" | Enum.map(children, &outline(&1, depth + 1))]
  end

  defp indent(depth), do: String.duplicate("  ", depth)

  ## Tab order

  @doc "A stop's identity in a walk: its id, else its tag and tree position."
  @spec stop_key(map()) :: String.t()
  def stop_key(%{unidentified: true}), do: "?"
  def stop_key(%{id: id}) when is_binary(id), do: id
  def stop_key(%{tag: tag, index: index}), do: "#{tag}@#{index}"
  def stop_key(_other), do: "?"

  @doc """
  What has keyboard focus in `model`: `{:element, element}`, `:unidentified` (something
  the layout doesn't record) or `:none`.
  """
  @spec focused(map()) :: {:element, map()} | :unidentified | :none
  def focused(model) do
    case model.elements |> Enum.filter(& &1.focused) |> Enum.max_by(& &1.order, fn -> nil end) do
      nil -> if model[:focus], do: :unidentified, else: :none
      element -> {:element, element}
    end
  end

  @doc """
  Whether a Tab walk that observed `steps` (each `focused/1`, the latest first) is over:
  nothing to focus, back at a stop it saw before, or stuck on one.
  """
  @spec walk_over?([term()]) :: boolean()
  def walk_over?([:none]), do: true

  def walk_over?(steps) do
    [last | earlier] = Enum.map(steps, &step_key/1)
    {run, before} = Enum.split_while(earlier, &(&1 == last))

    cond do
      last in [nil, "?"] -> false
      length(run) + 1 >= @trap_presses -> true
      # Still there after one press: press again to see whether it moves on.
      run != [] -> false
      true -> last in before
    end
  end

  defp step_key({:element, element}), do: stop_key(element)
  defp step_key(:unidentified), do: "?"
  defp step_key(:none), do: nil

  @doc """
  The open modal dialog a Tab walk has to stay in (the topmost), or nil: its tree `index`,
  `id`, `title` and the control to `start` the walk from (its first enabled control with
  an id that takes focus, nil when there is none).
  """
  @spec modal(map()) :: map() | nil
  def modal(%{dialogs: []}), do: nil

  def modal(model) do
    dialog = List.last(model.dialogs)
    attrs = model.nodes[dialog].attrs

    start =
      model.elements
      |> Enum.filter(
        &(dialog in [&1.index | &1.ancestors] and is_binary(&1.id) and &1.enabled and
            ("focus" in &1.features or &1.editable == true or &1.tag in @component_tags))
      )
      |> Enum.min_by(& &1.index, fn -> nil end)

    %{index: dialog, id: attrs[:id], title: attrs[:title], start: start}
  end

  @doc """
  The Tab order from a walk's `forward` steps (and Shift+Tab's `reverse` ones, or nil),
  with what is wrong with it: `%{stops:, reverse:, complete:, problems:}`. Each stop has
  `id`, `role`, `name`, `tag`, `rect` and `visible` (or `unidentified: true`); each
  problem a `kind` (`trap`, `incomplete`, `hidden`, `lost`, `unidentified`, `double`,
  `reverse`),
  a `message` and, when there is one, the `element`.
  """
  @spec tab_report([term()], [term()] | nil, map(), map() | nil) :: map()
  def tab_report(forward, reverse, model, modal \\ nil) do
    {stops, complete, problems} = order(forward, "Tab")
    # A walk in a modal starts on its first control without counting it: begin there.
    stops = from_start(stops, modal)

    {reverse_stops, reverse_problems} =
      case reverse do
        nil ->
          {nil, []}

        steps ->
          {back, back_complete, back_problems} = order(steps, "Shift+Tab")
          {back, back_problems ++ reverse_mismatch(stops, complete, back, back_complete)}
      end

    hidden =
      for %{visible: false} = stop <- stops,
          do:
            problem(
              "hidden",
              stop,
              "Tab stop #{describe(stop)} is not visible: #{hidden_reason(stop, model)}"
            )

    %{
      stops: stops,
      reverse: reverse_stops,
      complete: complete,
      problems: Enum.uniq_by(problems ++ hidden ++ reverse_problems, &{&1.kind, &1[:element]})
    }
    |> then(&if(modal, do: Map.put(&1, :modal, Map.take(modal, [:id, :title])), else: &1))
  end

  defp from_start(stops, %{start: %{} = start}) do
    key = stop_key(start)

    case Enum.split_while(stops, &(stop_key(&1) != key)) do
      {before, [_ | _] = from} -> from ++ before
      {_all, []} -> stops
    end
  end

  defp from_start(stops, _modal), do: stops

  # `{stops, complete, problems}` from the steps of one walk.
  defp order([:none], _key), do: {[], true, []}

  defp order(steps, key) do
    initial = %{stops: [], keys: [], problems: [], complete: false, done: false, repeat: 0}

    state =
      Enum.reduce(steps, initial, fn step, state ->
        if state.done, do: state, else: order_step(step, state, key)
      end)

    # A single stop Tab keeps coming back to.
    state =
      if match?([_], state.keys) and state.repeat > 0,
        do: %{state | complete: true, done: true},
        else: state

    problems =
      if state.done,
        do: state.problems,
        else: [
          problem(
            "incomplete",
            nil,
            "#{key} didn't come back to the first stop in #{length(steps)} presses " <>
              "(#{state.stops |> Enum.reverse() |> Enum.map_join(", ", &describe/1)})"
          )
          | state.problems
        ]

    {Enum.reverse(state.stops), state.complete, Enum.reverse(problems)}
  end

  defp order_step({:element, element}, state, key) do
    stop = stop(element)
    stop_key = stop_key(stop)

    cond do
      match?([_, _ | _], state.keys) and stop_key == List.last(state.keys) ->
        %{state | complete: true, done: true, problems: doubled(state, key)}

      state.keys != [] and stop_key == hd(state.keys) ->
        stay(state, stop, key)

      # Back at a stop with only unidentified ones before it: they may be where the walk
      # started, so it has come round (they can't be told apart to say otherwise).
      stop_key in state.keys and only_unidentified_before?(state, stop_key) ->
        %{state | complete: true, done: true, problems: doubled(state, key)}

      stop_key in state.keys ->
        loop = state.stops |> Enum.reverse() |> Enum.drop_while(&(stop_key(&1) != stop_key))
        first = List.last(state.stops)

        trap(
          state,
          loop,
          "#{key} cycles through #{Enum.map_join(loop, ", ", &describe/1)} and never comes " <>
            "back to the first stop #{describe(first)}"
        )

      true ->
        moved_on(state, stop, stop_key, key)
    end
  end

  defp order_step(:unidentified, state, key) do
    problem =
      problem(
        "unidentified",
        nil,
        "#{key} focused an element the layout doesn't record (a control without an id, " <>
          "or a part of one) after #{previous(state)}"
      )

    %{
      state
      | stops: [%{unidentified: true} | state.stops],
        keys: ["?" | state.keys],
        problems: [problem | doubled(state, key)],
        repeat: 0
    }
  end

  defp order_step(:none, state, key) do
    message = "#{key} after #{previous(state)} took focus away from every element"
    %{state | problems: [problem("lost", nil, message) | doubled(state, key)], repeat: 0}
  end

  defp only_unidentified_before?(state, stop_key) do
    state.stops
    |> Enum.reverse()
    |> Enum.take_while(&(stop_key(&1) != stop_key))
    |> Enum.all?(&match?(%{unidentified: true}, &1))
  end

  # Focus is still on the last stop: a trap once Tab has failed to move it repeatedly
  # (with a single stop seen, Tab may only be coming back to it).
  defp stay(state, stop, key) do
    repeat = state.repeat + 1

    if repeat >= @trap_presses - 1 and match?([_, _ | _], state.keys),
      do: trap(state, [stop], "#{key} doesn't move focus off #{describe(stop)}"),
      else: %{state | repeat: repeat}
  end

  defp moved_on(state, stop, stop_key, key) do
    %{
      state
      | stops: [stop | state.stops],
        keys: [stop_key | state.keys],
        problems: doubled(state, key),
        repeat: 0
    }
  end

  # The problems, with the last stop's when Tab stayed on it for more than one press.
  defp doubled(%{repeat: 0} = state, _key), do: state.problems

  defp doubled(%{repeat: repeat, stops: [last | _]} = state, key) do
    message =
      "#{key} stays on #{describe(last)} for #{repeat + 1} presses: it holds more than " <>
        "one Tab stop (an inner part the layout doesn't record)"

    [problem("double", last, message) | state.problems]
  end

  defp trap(state, [element | _] = _loop, message),
    do: %{state | problems: [problem("trap", element, message) | state.problems], done: true}

  # A problem a walk found, about `element` (nil when it is about no one stop).
  defp problem(kind, nil, message), do: %{kind: kind, message: message}
  defp problem(kind, element, message), do: %{kind: kind, element: element, message: message}

  defp previous(%{stops: []}), do: "the start"
  defp previous(%{stops: [stop | _]}), do: describe(stop)

  # Tab's order is a cycle: Shift+Tab may start anywhere in it.
  defp reverse_mismatch(stops, true, back, true) do
    forward = stops |> Enum.map(&stop_key/1) |> Enum.reverse()
    backward = Enum.map(back, &stop_key/1)

    {before, from} = Enum.split_while(backward, &(&1 != List.first(forward)))

    if from ++ before == forward,
      do: [],
      else: [
        problem(
          "reverse",
          nil,
          "Shift+Tab visits #{Enum.map_join(back, ", ", &describe/1)}, not Tab's order " <>
            "reversed (#{stops |> Enum.reverse() |> Enum.map_join(", ", &describe/1)})"
        )
      ]
  end

  defp reverse_mismatch(_stops, _complete, _back, _back_complete), do: []

  defp stop(element) do
    %{
      id: element.id,
      index: element.index,
      tag: element.tag,
      role: element.role,
      name: element.name,
      rect: rect(element),
      visible: element.visible and element.width > 0 and element.height > 0
    }
  end

  defp describe(%{unidentified: true}), do: "an unidentified element"
  defp describe(stop), do: Model.describe(stop)

  defp hidden_reason(stop, model) do
    [x, y, w, h] = stop.rect
    {_vx, _vy, vw, vh} = model.viewport

    cond do
      w <= 0 or h <= 0 ->
        "it has no size (#{w}×#{h})"

      Model.intersect({x, y, w, h}, model.viewport) == nil ->
        "it is outside the #{vw}×#{vh} window"

      true ->
        "a container clips it out of view"
    end
  end

  ## Contrast

  @doc """
  The WCAG contrast ratio of two colors (`[r, g, b]` or `[r, g, b, a]`, channels 0..1;
  alpha ignored): from 1 to 21.
  """
  @spec contrast_ratio([number()], [number()]) :: float()
  def contrast_ratio(a, b) do
    {light, dark} = Enum.min_max_by([luminance(a), luminance(b)], &(-&1))
    (light + 0.05) / (dark + 0.05)
  end

  @doc "A color's WCAG relative luminance (sRGB channels 0..1)."
  @spec luminance([number()]) :: float()
  def luminance([r, g, b | _alpha]),
    do: 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)

  defp linear(c) when c <= 0.03928, do: c / 12.92
  defp linear(c), do: :math.pow((c + 0.055) / 1.055, 2.4)

  @doc "`top` (`[r, g, b, a]`) drawn over the opaque `bottom` (`[r, g, b]`)."
  @spec over([number()], [number()]) :: [float()]
  def over([r, g, b, a], [br, bg, bb | _]),
    do: [r * a + br * (1 - a), g * a + bg * (1 - a), b * a + bb * (1 - a)]

  def over([r, g, b], _bottom), do: [r / 1, g / 1, b / 1]

  @doc "Whether text of `size` points and `weight` is large text for WCAG (lower ratio)."
  @spec large_text?(number() | nil, number() | nil) :: boolean()
  def large_text?(size, _weight) when is_number(size) and size >= 24, do: true

  def large_text?(size, weight) when is_number(size) and is_number(weight),
    do: size >= 18.66 and weight >= 700

  def large_text?(_size, _weight), do: false

  @doc """
  The text and background colors in a region of an image (`[x0, y0, x1, y1]` pixels):
  the background is the most common color, the text the one that contrasts with it
  most (the core of a glyph, past its anti-aliased edge). Nil when the region is a
  single color.
  """
  @spec region_colors(GPUI.Inspector.PNG.image(), [integer()]) ::
          {[float()], [float()]} | nil
  def region_colors(%{width: width, height: height, pixels: pixels}, [x0, y0, x1, y1]) do
    {x0, x1} = {max(x0, 0), min(x1, width)}
    {y0, y1} = {max(y0, 0), min(y1, height)}

    colors =
      if x1 > x0 and y1 > y0,
        do:
          for(
            y <- y0..(y1 - 1)//1,
            <<r, g, b, _a <- binary_part(pixels, (y * width + x0) * 4, (x1 - x0) * 4)>>,
            do: {r, g, b}
          )
          |> Enum.frequencies(),
        else: %{}

    case map_size(colors) do
      count when count < 2 ->
        nil

      _many ->
        {background, _count} = Enum.max_by(colors, &elem(&1, 1))
        background = unit(background)

        foreground =
          colors
          |> Map.keys()
          |> Enum.map(&unit/1)
          |> Enum.max_by(&contrast_ratio(&1, background))

        {foreground, background}
    end
  end

  defp unit({r, g, b}), do: [r / 255, g / 255, b / 255]

  defp contrast_findings(model, elements, rules, image) do
    if "contrast" in rules do
      {styled, unknown} =
        elements
        |> Enum.filter(&contrast_subject?/1)
        |> Enum.map(&{&1, style_colors(model, &1)})
        |> Enum.split_with(&match?({_element, {:ok, _fg, _bg}}, &1))

      style_findings =
        for {element, {:ok, fg, bg}} <- styled,
            finding = contrast_finding(element, fg, bg, "style"),
            do: finding

      {pixel_findings, measured, unchecked} =
        pixel_contrast(Enum.map(unknown, &elem(&1, 0)), image)

      {style_findings ++ pixel_findings,
       %{style: length(styled), pixels: measured, unchecked: unchecked}}
    else
      {[], %{style: 0, pixels: 0, unchecked: []}}
    end
  end

  # Visible text: text runs, and the labels components draw themselves.
  # WCAG exempts inactive controls: disabled ones, and text inside them, are left out.
  defp contrast_subject?(element) do
    element.visible and element.enabled and
      ((element.tag == "text" and not blank?(element[:text])) or
         (element.tag in @component_tags and not blank?(element.name)))
  end

  # `{:ok, text, background}` from the recorded styles, or `:unknown`: the text run's own
  # background and the colors painted before it under its centre, down to the first
  # opaque one.
  defp style_colors(model, %{tag: "text", color: [_, _, _, _] = color} = element) do
    point = Model.center(element)
    below = model |> Model.stack(point) |> Enum.filter(&(&1.order < element.order))

    [element | below]
    |> Enum.reduce_while([], fn layer, layers ->
      case layer do
        %{tag: tag} when tag in ["img" | @component_tags] -> {:halt, :unknown}
        %{background: []} -> {:halt, :unknown}
        %{background: [_, _, _, a] = fill} when a >= 0.999 -> {:halt, {:opaque, [fill | layers]}}
        %{background: [_, _, _, _] = fill} -> {:cont, [fill | layers]}
        _no_background -> {:cont, layers}
      end
    end)
    |> case do
      {:opaque, [base | above]} ->
        background = Enum.reduce(above, Enum.take(base, 3), &over/2)
        {:ok, over(color, background), background}

      _unknown ->
        :unknown
    end
  end

  defp style_colors(_model, _element), do: :unknown

  defp pixel_contrast([], _image), do: {[], 0, []}

  defp pixel_contrast(elements, image) do
    case image && image.() do
      {:ok, %{image: pixels, scale: scale}} ->
        measured = Enum.map(elements, &{&1, region_colors(pixels, pixel_rect(&1, scale))})

        findings =
          for {element, {fg, bg}} <- measured,
              finding = contrast_finding(element, fg, bg, "pixels"),
              do: finding

        unchecked =
          for {element, nil} <- measured, do: unchecked_entry(element, "no text drawn there")

        {findings, length(elements) - length(unchecked), unchecked}

      {:error, reason} ->
        {[], 0, Enum.map(elements, &unchecked_entry(&1, "no capture: #{reason}"))}

      nil ->
        {[], 0, Enum.map(elements, &unchecked_entry(&1, "pixel measurement off"))}
    end
  end

  defp pixel_rect(element, scale) do
    {x, y, w, h} = element.visible_rect
    [floor(x * scale), floor(y * scale), ceil((x + w) * scale), ceil((y + h) * scale)]
  end

  defp unchecked_entry(element, reason),
    do: %{element: summary(element), reason: "styles can't tell its colors; #{reason}"}

  defp contrast_finding(element, fg, bg, source) do
    ratio = contrast_ratio(fg, bg)
    large = large_text?(element[:font_size], element[:font_weight])
    required = if large, do: 3.0, else: 4.5

    if ratio < required do
      finding(
        "contrast",
        element,
        "#{what(element)} has contrast #{Float.round(ratio, 2)}:1 (#{hex(fg)} on #{hex(bg)}, " <>
          "#{if large, do: "large", else: "normal"} text needs #{required}:1; measured from #{source})",
        fix:
          "darken or lighten the text or its background until the ratio is at least " <>
            "#{required}:1",
        ratio: Float.round(ratio, 2),
        required: required,
        foreground: hex(fg),
        background: hex(bg),
        source: source
      )
    end
  end

  @doc "A color as `#rrggbb`."
  @spec hex([number()]) :: String.t()
  def hex([r, g, b | _alpha]) do
    "#" <>
      Enum.map_join(
        [r, g, b],
        &(round(&1 * 255)
          |> Integer.to_string(16)
          |> String.pad_leading(2, "0")
          |> String.downcase())
      )
  end

  ## Findings

  defp finding(rule, element, message, opts) do
    %{
      rule: rule,
      severity: opts[:severity] || severity(rule),
      element: summary(element),
      message: message,
      fix: Keyword.fetch!(opts, :fix)
    }
    |> Map.merge(Map.new(Keyword.drop(opts, [:severity, :fix])))
  end

  defp severity(rule), do: Enum.find_value(@rules, &(&1.id == rule && &1.severity))

  defp summary(element) do
    %{
      id: element[:id],
      role: element[:role],
      name: element[:name],
      tag: element[:tag],
      rect: if(Map.has_key?(element, :x), do: rect(element), else: [0, 0, 0, 0])
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp rect(element),
    do: Enum.map([element.x, element.y, element.width, element.height], &round_point/1)

  defp round_point(value) when is_float(value), do: Float.round(value, 1)
  defp round_point(value), do: value

  defp what(element),
    do: element |> Model.describe() |> then(&if(&1 == "", do: "an element", else: &1))
end
