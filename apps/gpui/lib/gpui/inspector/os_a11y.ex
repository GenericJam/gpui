defmodule GPUI.Inspector.OSA11y do
  @moduledoc """
  What the operating system's accessibility API exposes for a window, compared with the
  inspector's accessibility tree (`GPUI.Inspector.aria_snapshot/2`): the check behind
  `GPUI.Inspector.os_a11y/2`. The inspector reads roles, names and states from the layout;
  this reads what screen readers get, from GPUI's AccessKit tree through the platform's
  adapter, and says where the two disagree.

  ## The platform-neutral tree

  A platform reader (UI Automation on Windows, `GPUI.Inspector.OSA11y.UIA`;
  NSAccessibility on macOS, `GPUI.Inspector.OSA11y.AX`; AT-SPI on Linux,
  `GPUI.Inspector.OSA11y.ATSPI`) turns what its API exposes into nodes of the shape
  `aria_snapshot/2`'s `format: :tree` gives, so `GPUI.Inspector.A11y.outline/1` prints
  them and `diff/3` compares them:

    * `role` - the role a screen reader presents, in the inspector's vocabulary
      (`button`, `checkbox`, `textbox`, `text`, ...); a platform role without a
      counterpart is the platform's name for it in lower case (`pane`);
    * `name`, `id` (the author id: UI Automation's AutomationId, AXIdentifier, AT-SPI's
      accessible id), `value`, `description`;
    * state: `checked` (`true`, `false` or `"mixed"`), `selected`, `expanded`,
      `focused`, `enabled: false`, `live` (`"polite"` or `"assertive"`);
    * `offscreen: true` for an element the platform reports outside the visible area;
    * `native` - the platform's own description (UI Automation: `control_type`,
      `localized_control_type`, `aria_role`, `class_name`, `framework_id`; AT-SPI:
      `atspi_role`, `localized_role`);
    * `rect` - `[x, y, width, height]` in window points;
    * `children`.

  A reader returns `t:tree/0`: the nodes under the window, the window's name, whether the
  platform reports keyboard focus in the window now (`focus`), and `equivalent_roles`:
  inspector roles its API has no counterpart for, each with the roles that stand in for
  it (UI Automation has no switch: a switch is a button with a toggle state).

  ## The comparison

  `diff/3` lines the two trees up in reading order (depth first). Unnamed containers
  without an id (`group`, `pane`, `generic`, `custom`), the platform's grouping, are left
  out on both sides, and so is text a named node already says, as `aria_snapshot/2`
  leaves it out. Nodes with the same `id` pair first; the rest pair in order by role and
  name, then by name alone. Each difference has a `kind`:

    * `missing` - the inspector has the node; the platform doesn't expose it;
    * `extra` - the platform exposes a node the inspector doesn't have;
    * `role`, `name`, `description`, `value`, `state` (`checked`, `selected`,
      `expanded`, `enabled`) or `live` - a paired node differs;
    * `order` - a paired node is read at another place;
    * `focus` - the platform has keyboard focus on another node, compared only while it
      reports focus in the window (on Windows, while the window is the foreground one; on
      Linux, while its frame is active).

  It also has the `element` (`role`, `name`, `id`; the inspector's, or the platform's for
  `extra`), what the `inspector` has, what the `os` has and a `message`.

  Selects compare the selected option's label, while `aria_snapshot/2` keeps its
  application value. The OS comparison's expected tree also includes off-screen live
  regions: their announcements remain accessible without a visible rectangle.
  """

  alias GPUI.Inspector.A11y

  @typedoc "A node of the platform-neutral tree (see the module documentation)."
  @type tree_node :: %{
          required(:role) => String.t(),
          optional(:name) => String.t(),
          optional(:id) => String.t(),
          optional(:value) => String.t() | number(),
          optional(:description) => String.t(),
          optional(:checked) => boolean() | String.t(),
          optional(:selected) => boolean(),
          optional(:expanded) => boolean(),
          optional(:focused) => boolean(),
          optional(:enabled) => false,
          optional(:live) => String.t(),
          optional(:offscreen) => true,
          optional(:native) => map(),
          optional(:rect) => [number()],
          optional(:children) => [tree_node()]
        }

  @typedoc "What a platform reader returns (`GPUI.Inspector.OSA11y.Tree`)."
  @type tree :: GPUI.Inspector.OSA11y.Tree.t()

  @typedoc "One difference (see the module documentation)."
  @type difference :: %{
          kind: String.t(),
          element: map(),
          inspector: term(),
          os: term(),
          message: String.t()
        }

  @kinds ~w(missing extra role name description value state live order focus)
  @containers ~w(group pane generic custom none presentation scrollable)
  @valued ~w(textbox combobox slider spinbutton progress progressbar progressindicator)
  @numeric ~w(slider spinbutton progress progressbar progressindicator)
  @states [:checked, :selected, :expanded, :enabled]

  @doc """
  The neutral tree of what a display read (`c:GPUI.Display.os_accessibility/2`), by the
  reader of its `api`: `"uia"` (`GPUI.Inspector.OSA11y.UIA`), `"ax"`
  (`GPUI.Inspector.OSA11y.AX`) or `"atspi"` (`GPUI.Inspector.OSA11y.ATSPI`).
  """
  @spec read(map()) :: tree()
  def read(%{api: "uia"} = read), do: __MODULE__.UIA.tree(read)
  def read(%{api: "ax"} = read), do: __MODULE__.AX.tree(read)
  def read(%{api: "atspi"} = read), do: __MODULE__.ATSPI.tree(read)

  @doc """
  Whether the operating system this runs on has a reader: Windows (UI Automation), macOS
  (NSAccessibility) and Linux (AT-SPI).
  """
  @spec reader?() :: boolean()
  def reader?,
    do:
      match?({:win32, _}, :os.type()) or match?({:unix, :darwin}, :os.type()) or
        match?({:unix, :linux}, :os.type())

  @doc "The kinds of difference, in the order `diff/3` reports them."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The report `GPUI.Inspector.os_a11y/2` gives: the platform's tree (`snapshot`, its
  outline, or `nodes` with `format: :tree`) and the `differences` from the inspector's
  nodes (`diff/3`) with their `counts` by kind and how many nodes each side `compared`.
  """
  @spec report(tree(), [map()], keyword()) :: map()
  def report(os, inspector_nodes, opts \\ []) do
    %{differences: differences, compared: compared} = diff(inspector_nodes, os, opts)

    tree =
      case opts[:format] do
        format when format in [:tree, "tree"] -> %{nodes: os.nodes}
        _yaml -> %{snapshot: A11y.outline(os.nodes)}
      end

    Map.merge(tree, %{
      platform: os.platform,
      api: os.api,
      window: os.name,
      focus:
        if(os.focus == true, do: %{compared: true}, else: %{compared: false, reason: os.focus}),
      differences: differences,
      counts: Enum.frequencies_by(differences, & &1.kind),
      compared: compared
    })
  end

  @doc """
  The differences between the inspector's accessibility nodes (`aria_snapshot/2`,
  `format: :tree`) and a platform's tree, in the order of `kinds/0`, each kind in reading
  order. Returns `%{differences: [...], compared: %{inspector: n, os: n, paired: n}}`.
  """
  @spec diff([map()], tree(), keyword()) :: %{differences: [difference()], compared: map()}
  def diff(inspector_nodes, os, _opts \\ []) do
    equivalent = os.equivalent_roles
    expected = flatten(inspector_nodes)
    actual = flatten(os.nodes)
    pairs = pair(expected, actual, equivalent)
    paired_expected = MapSet.new(pairs, &elem(&1, 0).index)
    paired_actual = MapSet.new(pairs, &elem(&1, 1).index)
    api = os.api_name

    differences =
      Enum.concat([
        for(e <- expected, e.index not in paired_expected, do: missing(e, api)),
        for(a <- actual, a.index not in paired_actual, do: extra(a, api)),
        Enum.flat_map(pairs, &compare(&1, equivalent, api)),
        order(pairs, api),
        focus(expected, actual, pairs, os.focus, api)
      ])
      |> Enum.with_index()
      |> Enum.sort_by(fn {difference, position} ->
        {Enum.find_index(@kinds, &(&1 == difference.kind)), position}
      end)
      |> Enum.map(&elem(&1, 0))

    %{
      differences: differences,
      compared: %{inspector: length(expected), os: length(actual), paired: length(pairs)}
    }
  end

  ## Reading order

  # Off-screen controls aren't in the visual snapshot, but live regions still reach
  # assistive technology. Follow off-screen wrappers only to find those regions.
  defp flatten(nodes) do
    nodes
    |> Enum.flat_map(&walk(&1, "", false))
    |> Enum.with_index(fn node, index -> Map.put(node, :index, index) end)
  end

  defp walk(node, said, inherited_offscreen) do
    children = node[:children] || []
    offscreen = inherited_offscreen or node[:offscreen] == true

    cond do
      offscreen and node[:live] not in ["polite", "assertive", :polite, :assertive] ->
        Enum.flat_map(children, &walk(&1, said, true))

      container?(node) ->
        Enum.flat_map(children, &walk(&1, said, offscreen))

      node.role == "text" and said?(node[:name], said) ->
        []

      true ->
        name = node[:name] || ""
        [Map.delete(node, :children) | Enum.flat_map(children, &walk(&1, name, offscreen))]
    end
  end

  defp container?(node),
    do:
      node.role in @containers and blank?(node[:name]) and is_nil(node[:id]) and
        node[:live] not in ["polite", "assertive", :polite, :assertive]

  defp said?(text, said), do: not blank?(text) and String.contains?(said, squish(text))

  ## Pairing

  defp pair(expected, actual, equivalent) do
    {by_id, expected, actual} = pair_ids(expected, actual)
    {by_role, expected, actual} = pair_in_order(expected, actual, &role_key(&1, equivalent))
    {by_name, _expected, _actual} = pair_in_order(expected, actual, &name_key/1)
    Enum.sort_by(by_id ++ by_role ++ by_name, &elem(&1, 0).index)
  end

  defp pair_ids(expected, actual) do
    expected_ids = unique_ids(expected)
    actual_ids = unique_ids(actual)

    pairs =
      for {id, e} <- expected_ids, a = actual_ids[id], do: {e, a}

    {pairs, unpaired(expected, pairs, 0), unpaired(actual, pairs, 1)}
  end

  defp unique_ids(entries) do
    entries
    |> Enum.filter(&is_binary(&1[:id]))
    |> Enum.group_by(& &1.id)
    |> Enum.flat_map(fn
      {id, [entry]} -> [{id, entry}]
      {_id, _several} -> []
    end)
    |> Map.new()
  end

  defp unpaired(entries, pairs, side) do
    taken = MapSet.new(pairs, &elem(&1, side).index)
    Enum.reject(entries, &(&1.index in taken))
  end

  # Pairs the entries whose keys line up in order (the longest common subsequence); an
  # entry whose key is nil pairs with nothing.
  defp pair_in_order(expected, actual, key) do
    keyed = fn entries ->
      Enum.map(entries, fn entry -> {key.(entry) || {:unpaired, entry.index}, entry} end)
    end

    pairs =
      expected
      |> keyed.()
      |> Enum.map(&elem(&1, 0))
      |> List.myers_difference(actual |> keyed.() |> Enum.map(&elem(&1, 0)))
      |> lined_up(expected, actual, [])

    {pairs, unpaired(expected, pairs, 0), unpaired(actual, pairs, 1)}
  end

  defp lined_up([], _expected, _actual, pairs), do: Enum.reverse(pairs)

  defp lined_up([{:eq, keys} | script], expected, actual, pairs) do
    count = length(keys)
    {e, expected} = Enum.split(expected, count)
    {a, actual} = Enum.split(actual, count)
    lined_up(script, expected, actual, Enum.reverse(Enum.zip(e, a), pairs))
  end

  defp lined_up([{:del, keys} | script], expected, actual, pairs),
    do: lined_up(script, Enum.drop(expected, length(keys)), actual, pairs)

  defp lined_up([{:ins, keys} | script], expected, actual, pairs),
    do: lined_up(script, expected, Enum.drop(actual, length(keys)), pairs)

  defp role_key(entry, equivalent),
    do: {role_class(entry.role, equivalent), squish(entry[:name] || "")}

  defp name_key(entry), do: if(not blank?(entry[:name]), do: squish(entry.name))

  # An inspector role the platform has no counterpart for lines up with its stand-in.
  defp role_class(role, equivalent) do
    case equivalent[role] do
      [stand_in | _others] -> stand_in
      _none -> role
    end
  end

  ## Comparing a pair

  defp compare({e, a} = pair, equivalent, api) do
    [
      role_difference(pair, equivalent, api),
      text_difference(:name, e[:name], a[:name], pair, api),
      text_difference(:description, e[:description], a[:description], pair, api),
      value_difference(pair, api),
      state_difference(pair, api),
      live_difference(pair, api)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp role_difference({e, a}, equivalent, api) do
    unless e.role == a.role or a.role in Map.get(equivalent, e.role, []) do
      difference("role", e, e.role, a.role, "#{api} presents it as #{article(a.role)}")
    end
  end

  defp text_difference(key, expected, actual, {e, _a}, api) do
    unless squish(expected || "") == squish(actual || "") do
      said = if blank?(actual), do: "no #{key}", else: "the #{key} #{inspect(actual)}"
      difference(Atom.to_string(key), e, expected, actual, "#{api} gives it #{said}")
    end
  end

  defp value_difference({e, a}, api) do
    expected = expected_value(e)

    if e.role in @valued and not same_value?(e.role, expected, a[:value]) do
      difference(
        "value",
        e,
        expected,
        a[:value],
        "#{api} gives its value as #{inspect(a[:value])}"
      )
    end
  end

  # Native selects expose their selected label, not the backing application key.
  # Free text in an editable combobox (not one of its options) remains literal text.
  defp expected_value(%{role: "combobox", value: value, options: options})
       when not is_nil(value) do
    case Enum.find(options, &(&1[:value] == value)) do
      %{label: label} -> label
      _unlisted -> value
    end
  end

  defp expected_value(node), do: node[:value]

  # A numeric role's values (a slider's) compare as numbers; a text field's or a
  # combobox's as the text they are ("00123" isn't "123"). nil is "".
  defp same_value?(role, expected, actual) when role in @numeric do
    case {number(expected), number(actual)} do
      {x, y} when is_float(x) and is_float(y) -> abs(x - y) < 1.0e-6
      _text -> to_string(expected) == to_string(actual)
    end
  end

  defp same_value?(_role, expected, actual), do: to_string(expected) == to_string(actual)

  defp number(value) when is_number(value), do: value / 1

  defp number(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> number
      _not_a_number -> nil
    end
  end

  defp number(_other), do: nil

  defp state_difference({e, a}, api) do
    {expected, actual} =
      @states
      |> Enum.map(&{&1, state(e, &1), state(a, &1)})
      |> Enum.reject(fn {_state, x, y} -> x == y end)
      |> Enum.reduce({%{}, %{}}, fn {state, x, y}, {xs, ys} ->
        {Map.put(xs, state, x), Map.put(ys, state, y)}
      end)

    if actual != %{} do
      said = Enum.map_join(actual, ", ", fn {state, value} -> "#{state} #{inspect(value)}" end)
      difference("state", e, expected, actual, "#{api} gives its state as #{said}")
    end
  end

  # A checked state either side leaves out isn't compared unless the other side has one;
  # absent selected and expanded are false, absent enabled is true.
  defp state(node, :checked), do: node[:checked]
  defp state(node, :enabled), do: node[:enabled] != false
  defp state(node, key), do: node[key] == true

  defp live_difference({e, a}, api) do
    unless e[:live] == a[:live] do
      said = if a[:live], do: "live=#{a.live}", else: "not live"
      difference("live", e, e[:live], a[:live], "#{api} presents it as #{said}")
    end
  end

  ## Reading order

  # Pairs read in another order: those outside the longest run both sides read in the
  # same order.
  defp order(pairs, api) do
    kept = pairs |> Enum.map(&elem(&1, 1).index) |> increasing() |> MapSet.new()

    for {e, a} <- pairs, a.index not in kept do
      difference(
        "order",
        e,
        e.index + 1,
        a.index + 1,
        "#{api} reads it #{ordinal(a.index + 1)}, the inspector #{ordinal(e.index + 1)}"
      )
    end
  end

  # A longest increasing subsequence of distinct `values`: their longest common
  # subsequence with themselves sorted.
  defp increasing(values) do
    for {:eq, kept} <- List.myers_difference(Enum.sort(values), values),
        value <- kept,
        do: value
  end

  ## Focus

  defp focus(_expected, _actual, _pairs, reason, _api) when reason != true, do: []

  defp focus(expected, actual, pairs, true, api) do
    e = expected |> Enum.filter(& &1[:focused]) |> List.last()
    a = Enum.find(actual, & &1[:focused])
    partner = Map.new(pairs, fn {e, a} -> {e.index, a.index} end)

    cond do
      is_nil(e) and is_nil(a) ->
        []

      e && a && partner[e.index] == a.index ->
        []

      e ->
        said = if a, do: "on #{describe(a)}", else: "on nothing in the window"
        [difference("focus", e, true, a && element(a), "#{api} has keyboard focus #{said}")]

      true ->
        [
          difference(
            "focus",
            a,
            nil,
            element(a),
            "#{api} has keyboard focus on it; the inspector on nothing"
          )
        ]
    end
  end

  ## Differences

  defp missing(e, api),
    do: difference("missing", e, element(e), nil, "#{api} doesn't expose it")

  defp extra(a, api),
    do:
      difference(
        "extra",
        a,
        nil,
        element(a),
        "#{api} exposes it; the inspector has no such node"
      )

  defp difference(kind, node, inspector, os, message) do
    %{
      kind: kind,
      element: element(node),
      inspector: inspector,
      os: os,
      message: "#{describe(node)}: #{message}"
    }
  end

  defp element(node),
    do: node |> Map.take([:role, :name, :id]) |> Map.reject(&is_nil(elem(&1, 1)))

  defp describe(node) do
    [node.role, node[:name] && inspect(node.name), node[:id] && "##{node.id}"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp article(role) do
    if String.first(role) in ~w(a e i o u), do: "an #{role}", else: "a #{role}"
  end

  defp ordinal(n) when rem(n, 100) in 11..13, do: "#{n}th"
  defp ordinal(n) when rem(n, 10) == 1, do: "#{n}st"
  defp ordinal(n) when rem(n, 10) == 2, do: "#{n}nd"
  defp ordinal(n) when rem(n, 10) == 3, do: "#{n}rd"
  defp ordinal(n), do: "#{n}th"

  defp blank?(text), do: text in [nil, ""] or String.trim(to_string(text)) == ""
  defp squish(text), do: text |> to_string() |> String.split() |> Enum.join(" ")
end
