defmodule GPUI.Template do
  @moduledoc """
  HEEx-style template support for GPUI.

  This module intentionally reuses Phoenix LiveView's tag parser for the
  HEEx-compatible tokenizer/tree builder, then compiles the parsed tree into
  `%GPUI.Element{}` values instead of `%Phoenix.LiveView.Rendered{}`.

  Lowercase tags are renderer primitives. Native components use `GPUI.UI` or
  `GPUI.UI.Overlay`; their internal `ui_*` element tags are intentionally not a
  public template surface.

  Elements, components and slot entries take the HEEx directives `:if={expr}` (the
  node is rendered only when `expr` is truthy), `:else` (the node is rendered when the
  `:if` sibling right before it is not; `:else :if={expr}` continues the chain),
  `:for={pattern <- enumerable}` (the node is repeated per item; an `:if` on the same
  node filters the items) and, with `:for`, `:key={expr}` (each repeated node's `id`,
  in the attribute's place; a `nil` or repeated key raises `ArgumentError` under Mix's
  dev and test environments, and otherwise logs a warning and renders every item, see
  the templates guide and `config :gpui, :strict_keys`).

  `<template>` groups siblings without adding an element: it takes only `:if`,
  `:else` and `:for`, and its children take its place in the parent, so
  `<template :for={crumb <- crumbs}>` repeats a separator and a button per crumb
  inside one flex row.

  A template whose root carries `:if` or `:for`, or is a `<template>`, returns a
  list of elements (possibly empty) rather than one element; place it inside a
  parent element or splice it in with `{...}`.

  Each template records, in the module it is compiled in, the `phx-*` events it binds
  by name (`phx-click="save"`, on an element, a component or a slot entry, in a branch
  that may never render included) with their file and line: `bindings/1` lists them,
  and coverage reports (`GPUI.Inspector.Coverage`) say where each event never handled
  is bound. A name built in braces (`phx-click={"open-" <> id}`) is known only once
  rendered.
  """

  alias GPUI.Element
  alias Phoenix.LiveView.TagEngine.Parser

  require Logger

  @primitive_tag_lookup GPUI.Schema.components()
                        |> Enum.reject(&String.starts_with?(Atom.to_string(&1.tag), "ui_"))
                        |> Map.new(&{Atom.to_string(&1.tag), &1.tag})

  @doc "Compiles a HEEx-style GPUI template into an element tree."
  defmacro sigil_GPUI({:<<>>, meta, [source]}, _modifiers) when is_binary(source) do
    compile(source, __CALLER__, meta)
  end

  @spec compile(String.t(), Macro.Env.t(), keyword()) :: Macro.t()
  def compile(source, caller, meta \\ []) do
    %Parser{nodes: nodes} =
      Parser.parse!(source,
        caller: caller,
        file: caller.file || "nofile",
        line: source_line(meta, caller),
        indentation: Keyword.get(meta, :indentation, 0),
        tag_handler: GPUI.Template.Engine
      )

    ast =
      case Enum.reject(nodes, &blank_text?/1) do
        [node] -> [node] |> compile_children(caller) |> hd()
        [] -> raise ArgumentError, "GPUI templates require one root element"
        _nodes -> raise ArgumentError, "GPUI templates require exactly one root element"
      end

    record_bindings(nodes, caller)
    ast
  end

  @bindings_attribute :__gpui_template_bindings__

  @typedoc """
  An event a template binds by name: the attribute (`"phx-click"`), the event, the tag
  or component it is on, and where (`file` relative to the directory it was compiled
  from).
  """
  @type binding :: %{
          attr: String.t(),
          event: String.t(),
          tag: String.t(),
          file: String.t(),
          line: pos_integer()
        }

  @doc """
  The events `module`'s templates bind by name (see the module doc), sorted by file and
  line, and those of the components they call (`<Remote.function>`, `<.function>`): each
  called function's templates, and the components those call. `[]` for a module that
  isn't loaded or has no templates.
  """
  @spec bindings(module()) :: [binding()]
  def bindings(module) when is_atom(module) do
    {bindings, _seen} = reach({:module, module}, {[], MapSet.new()})
    bindings |> Enum.uniq() |> Enum.sort_by(&{&1.file, &1.line, &1.attr, &1.event})
  end

  # The bindings of the templates of `{:module, module}` (anywhere in it) or of one
  # component function `{module, function}`, and of the components they call. A function
  # component takes one argument, its assigns.
  defp reach(key, {bindings, seen} = acc) do
    module = key_module(key)

    if MapSet.member?(seen, key) or MapSet.member?(seen, {:module, module}) do
      acc
    else
      entries =
        for {kind, from, value} <- template_entries(module),
            in_scope?(key, from),
            do: {kind, value}

      acc = {for({:binding, binding} <- entries, do: binding) ++ bindings, MapSet.put(seen, key)}
      for {:component, target} <- entries, reduce: acc, do: (acc -> reach(target, acc))
    end
  end

  defp key_module({:module, module}), do: module
  defp key_module({module, _function}), do: module

  defp in_scope?({:module, _module}, _from), do: true
  defp in_scope?({_module, function}, from), do: from == {function, 1}

  defp template_entries(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__info__, 1),
      do: for({@bindings_attribute, [entry]} <- module.__info__(:attributes), do: entry),
      else: []
  end

  # Persisted in the module the template is compiled in, for `bindings/1` to read from
  # its compiled code: `{:binding, function, binding}` per literal `phx-*` attribute and
  # `{:component, function, {module, function}}` per component called, `function` the
  # `{name, arity}` the template is in (`nil` outside one).
  defp record_bindings(nodes, %Macro.Env{module: module} = caller) do
    if module != nil and Module.open?(module) do
      unless Module.has_attribute?(module, @bindings_attribute),
        do:
          Module.register_attribute(module, @bindings_attribute, accumulate: true, persist: true)

      file = Path.relative_to_cwd(caller.file || "nofile")

      for entry <- node_entries(nodes, file, caller),
          do: Module.put_attribute(module, @bindings_attribute, entry)
    end

    :ok
  end

  defp node_entries(nodes, file, caller),
    do: Enum.flat_map(nodes, &node_entry(&1, file, caller))

  defp node_entry({:block, type, name, attrs, children, meta, _close_meta}, file, caller),
    do: tag_entries(type, name, attrs, meta, file, caller) ++ node_entries(children, file, caller)

  defp node_entry({:self_close, type, name, attrs, meta}, file, caller),
    do: tag_entries(type, name, attrs, meta, file, caller)

  defp node_entry(_text_or_expression, _file, _caller), do: []

  defp tag_entries(type, name, attrs, meta, file, caller) do
    from = caller.function
    fallback = meta_line(meta, caller.line)

    bindings =
      for {"phx-" <> _ = attr, {:string, event, value_meta}, attr_meta} <- attrs, event != "" do
        line = meta_line(attr_meta, meta_line(value_meta, fallback))
        {:binding, from, %{attr: attr, event: event, tag: name, file: file, line: line}}
      end

    case type do
      :remote_component ->
        [{:component, from, remote_component_target(name, caller)} | bindings]

      :local_component ->
        [{:component, from, {caller.module, compile_time_atom(name)}} | bindings]

      _tag_or_slot ->
        bindings
    end
  end

  # A heredoc's content starts on the line after the one holding the sigil.
  defp source_line(meta, caller) do
    line = Keyword.get(meta, :line, caller.line)
    if Keyword.has_key?(meta, :indentation), do: line + 1, else: line
  end

  @directives ~w(:if :else :for :key)

  # The variable a keyed `:for` binds each item's key to; the item's `id` reads it.
  @key_var Macro.var(:key, __MODULE__)

  # Compiles sibling nodes in order. An `:if` node and the `:else` nodes right after it
  # become one conditional; everything else compiles on its own.
  defp compile_children(nodes, caller) do
    nodes
    |> Enum.reject(&blank_text?/1)
    |> Enum.map(&compile_child(&1, caller))
    |> chain_else(caller)
  end

  defp compile_child({:block, type, name, attrs, children, open_meta, close_meta}, caller)
       when type in [:tag, :remote_component, :local_component] do
    {directives, attrs} = split_directives(name, attrs, caller)
    node = {:block, type, name, attrs, children, open_meta, close_meta}
    {directives, compile_element(node, caller)}
  end

  defp compile_child({:self_close, type, name, attrs, meta}, caller)
       when type in [:tag, :remote_component, :local_component] do
    {directives, attrs} = split_directives(name, attrs, caller)
    {directives, compile_element({:self_close, type, name, attrs, meta}, caller)}
  end

  defp compile_child({:text, text, _meta}, _caller), do: {%{}, text}

  defp compile_child({:body_expr, expr, meta}, _caller) do
    {%{}, Code.string_to_quoted!(expr, line: meta.line, column: meta.column)}
  end

  defp compile_child({:eex, _type, expr, meta}, _caller) do
    {%{}, Code.string_to_quoted!(expr, line: meta.line, column: meta.column)}
  end

  # Folds `{directives, ast}` siblings: an `:if` without `:for` opens a chain, each
  # `:else :if` adds a branch to it and a plain `:else` closes it.
  defp chain_else(children, caller) do
    children
    |> Enum.reduce([], fn
      {%{else: _meta, if: condition} = directives, ast}, [{:chain, branches, :open} | rest]
      when not is_map_key(directives, :for) ->
        [{:chain, [{condition, ast} | branches], :open} | rest]

      {%{else: meta, if: _condition, for: _generator}, _ast}, _acc ->
        directive_error!(
          meta,
          caller,
          ":else takes either :if (else-if) or :for, not both; nest the filtered :for"
        )

      {%{else: _meta} = directives, ast}, [{:chain, branches, :open} | rest] ->
        [{:chain, branches, apply_directives(ast, directives)} | rest]

      {%{else: meta}, _ast}, _acc ->
        directive_error!(
          meta,
          caller,
          ":else must follow a sibling with :if (one without :for, where :if filters the items)"
        )

      {%{if: condition} = directives, ast}, acc when not is_map_key(directives, :for) ->
        [{:chain, [{condition, ast}], :open} | acc]

      {directives, ast}, acc ->
        [{:node, apply_directives(ast, directives)} | acc]
    end)
    |> Enum.reverse()
    |> Enum.map(&finish_chain/1)
  end

  defp finish_chain({:node, ast}), do: ast
  defp finish_chain({:chain, branches, :open}), do: finish_chain({:chain, branches, []})

  # `branches` are last first, so the first `:if` ends up outermost.
  defp finish_chain({:chain, branches, otherwise}) do
    Enum.reduce(branches, otherwise, fn {condition, ast}, otherwise ->
      quote(do: if(unquote(condition), do: unquote(ast), else: unquote(otherwise)))
    end)
  end

  # `<template>` adds no element: its children take its place in the parent.
  defp compile_element({:block, :tag, "template", attrs, children, meta, _close_meta}, caller) do
    fragment_attrs!(attrs, meta, caller)
    quote(do: List.flatten(unquote(compile_children(children, caller))))
  end

  defp compile_element({:self_close, :tag, "template", attrs, meta}, caller) do
    fragment_attrs!(attrs, meta, caller)
    []
  end

  defp compile_element({:block, :tag, name, attrs, children, open_meta, _close_meta}, caller) do
    quote do
      %Element{
        type: unquote(tag_atom(name, caller, open_meta)),
        attrs: unquote(compile_attrs(attrs, caller)),
        children: List.flatten(unquote(compile_children(children, caller)))
      }
    end
  end

  defp compile_element({:self_close, :tag, name, attrs, meta}, caller) do
    quote do
      %Element{
        type: unquote(tag_atom(name, caller, meta)),
        attrs: unquote(compile_attrs(attrs, caller)),
        children: []
      }
    end
  end

  defp compile_element({:block, component_type, name, attrs, children, _open, _close}, caller) do
    {slots, children} = Enum.split_with(children, &slot_node?/1)
    children = compile_children(children, caller)
    component_call(component_type, name, attrs, children, compile_slots(slots, caller), caller)
  end

  defp compile_element({:self_close, component_type, name, attrs, _meta}, caller) do
    component_call(component_type, name, attrs, [], [], caller)
  end

  # Takes `:if`, `:else`, `:for` and `:key` out of a node's attributes. `:key` becomes
  # the node's `id`, in its place, read from the key the comprehension binds per item.
  defp split_directives(tag, attrs, caller) do
    validate_unique_attrs!(attrs, caller)

    directives =
      for {name, value, meta} <- attrs, name in @directives, into: %{} do
        {name, {value, meta}}
      end

    for {name, {value, meta}} <- directives,
        name != ":else",
        not match?({:expr, _expr, _meta}, value) do
      directive_error!(
        meta,
        caller,
        "#{name} expects an expression in braces, as in #{name}={...}"
      )
    end

    with %{":else" => {value, meta}} when value != nil <- directives do
      directive_error!(
        meta,
        caller,
        ":else takes no value; put the condition on the :if before it, or use :else :if={...}"
      )
    end

    with %{":key" => {_value, meta}} when tag == "template" <- directives do
      directive_error!(
        meta,
        caller,
        ":key names one element; give each element inside <template> its own id"
      )
    end

    attrs =
      Enum.flat_map(attrs, fn
        {":key", _value, meta} -> [key_as_id(directives, attrs, meta, caller)]
        {name, _value, _meta} when name in @directives -> []
        attr -> [attr]
      end)

    {compile_directives(directives, caller), attrs}
  end

  defp key_as_id(directives, _attrs, meta, caller) when not is_map_key(directives, ":for"),
    do:
      directive_error!(
        meta,
        caller,
        ":key names the items of a :for; add :for={item <- items}"
      )

  defp key_as_id(_directives, attrs, meta, caller) do
    if List.keymember?(attrs, "id", 0),
      do: directive_error!(meta, caller, ":key sets the element's id; give either :key or id")

    {"id", {:quoted, @key_var}, meta}
  end

  defp compile_directives(directives, caller) do
    Enum.reduce(directives, %{}, fn
      {":if", {{:expr, expr, meta}, _attr_meta}}, acc ->
        Map.put(acc, :if, Code.string_to_quoted!(expr, line: meta.line, column: meta.column))

      {":for", {{:expr, expr, meta}, attr_meta}}, acc ->
        Map.put(acc, :for, generator!(expr, meta, attr_meta, caller))

      {":else", {nil, attr_meta}}, acc ->
        Map.put(acc, :else, attr_meta)

      {":key", {{:expr, expr, meta}, attr_meta}}, acc ->
        key = Code.string_to_quoted!(expr, line: meta.line, column: meta.column)
        location = "#{Path.relative_to_cwd(caller.file)}:#{meta_line(attr_meta, caller.line)}"
        Map.put(acc, :key, {key, location})
    end)
  end

  # `:for` takes exactly one generator: `pattern <- enumerable`.
  defp generator!(expr, meta, attr_meta, caller) do
    case Code.string_to_quoted!("[#{expr}]", line: meta.line, column: max(meta.column - 1, 1)) do
      [{:<-, _meta, [_pattern, _enumerable]} = generator] ->
        generator

      [{:<-, _meta, [_pattern, _enumerable]} | rest] ->
        description =
          if Enum.any?(rest, &match?({:<-, _meta, [_pattern, _enumerable]}, &1)),
            do: ":for takes one generator (item <- items); nest elements to repeat over several",
            else:
              ":for takes one generator and no filters; filter with :if beside it, " <>
                "as in :for={item <- items} :if={item.visible?}"

        directive_error!(attr_meta, caller, description)

      _not_generator ->
        directive_error!(
          attr_meta,
          caller,
          ":for expects a generator, as in :for={item <- items}; got: #{expr}"
        )
    end
  end

  defp fragment_attrs!([], _meta, _caller), do: :ok

  defp fragment_attrs!([{name, _value, _attr_meta} | _rest], meta, caller) do
    directive_error!(
      meta,
      caller,
      "<template> only groups its children and takes :if, :else and :for; " <>
        "move #{name} onto an element inside it"
    )
  end

  @doc false
  # A keyed `:for`'s `{key, render}` pairs, as nodes: each `render` gets its item's id,
  # the key as a string. A nil or repeated key raises when keys are strict (the default
  # under Mix's dev and test environments, see `strict_keys?/0`). Otherwise it logs a
  # warning once per template site and every item still renders under a unique id: the
  # first item with a key keeps it, later repeats get the first free `key~2`, `key~3`,
  # ..., and items whose key is nil the first free `nil~1`, `nil~2`, ... (never another
  # item's key or derived id), so components and focusable elements, which need an id,
  # render too.
  @spec __keyed__([{term(), (String.t() -> term())}], String.t()) :: [term()]
  def __keyed__(pairs, location) do
    ids = Enum.map(pairs, fn {key, _render} -> if key != nil, do: to_string(key) end)
    ids = if valid_keys?(ids), do: ids, else: repair_keys(ids, location)
    Enum.zip_with(pairs, ids, fn {_key, render}, id -> render.(id) end)
  end

  defp valid_keys?(ids) do
    Enum.reduce_while(ids, MapSet.new(), fn id, seen ->
      if id == nil or MapSet.member?(seen, id),
        do: {:halt, false},
        else: {:cont, MapSet.put(seen, id)}
    end) != false
  end

  defp repair_keys(ids, location) do
    strict? = strict_keys?()
    taken = ids |> Enum.reject(&is_nil/1) |> MapSet.new()

    {ids, {_seen, _taken, repeated, nils}} =
      Enum.map_reduce(ids, {MapSet.new(), taken, [], 0}, fn
        nil, _acc when strict? ->
          raise ArgumentError,
                ":key evaluated to nil at #{location}; give every item a key, as in :key={item.id}"

        nil, {seen, taken, repeated, nils} ->
          fallback = derived_key("nil", 1, taken)
          {fallback, {seen, MapSet.put(taken, fallback), repeated, nils + 1}}

        id, {seen, taken, repeated, nils} ->
          cond do
            not MapSet.member?(seen, id) ->
              {id, {MapSet.put(seen, id), taken, repeated, nils}}

            strict? ->
              raise ArgumentError,
                    "duplicate :key #{inspect(id)} at #{location}; keys must be unique among the items"

            true ->
              derived = derived_key(id, 2, taken)
              {derived, {seen, MapSet.put(taken, derived), [id | repeated], nils}}
          end
      end)

    warn_keys_once(location, repeated |> Enum.reverse() |> Enum.uniq(), nils)
    ids
  end

  defp derived_key(id, n, taken) do
    derived = "#{id}~#{n}"
    if MapSet.member?(taken, derived), do: derived_key(id, n + 1, taken), else: derived
  end

  defp warn_keys_once(location, repeated, nils) do
    warned = {__MODULE__, :key_warning, location}

    unless :persistent_term.get(warned, false) do
      :persistent_term.put(warned, true)

      problems =
        Enum.reject(
          [
            repeated != [] && "repeats #{Enum.map_join(repeated, ", ", &inspect/1)}",
            nils > 0 && "is nil for #{nils} item(s)"
          ],
          &(&1 == false)
        )

      Logger.warning([
        ":key at ",
        location,
        " ",
        Enum.intersperse(problems, " and "),
        "; repeats were rendered under ids key~2, key~3, ... and nil keys under ids nil~1, ",
        "nil~2, ... ",
        "Keys must be unique and non-nil: this raises where :gpui, :strict_keys is true ",
        "(by default under Mix's dev and test environments). Warned once per template."
      ])
    end
  end

  # Whether a nil or repeated `:key` raises: `config :gpui, :strict_keys`, by default
  # true when running under Mix in dev or test (as `:unknown_classes` reads Mix's
  # environment), false in a release or `MIX_ENV=prod`.
  defp strict_keys? do
    Application.get_env(
      :gpui,
      :strict_keys,
      Code.ensure_loaded?(Mix) and Mix.env() in [:dev, :test]
    )
  end

  defp directive_error!(meta, caller, description) do
    raise CompileError,
      file: caller.file,
      line: meta_line(meta, caller.line),
      description: description
  end

  # `:for` repeats the node and an `:if` beside it filters the items; an `:if` alone
  # (handled by `chain_else/2`) renders the node or nothing. Either way the parent
  # flattens the result into its children, so both read like a hand-written `for`/`if`
  # spliced in with `{...}`.
  defp apply_directives(ast, %{for: generator} = directives) do
    # The `:if` expression is one filter whatever it is: `nil` filters every item out,
    # and a literal list (truthy) is wrapped so `for` doesn't read it as its options.
    filters =
      case Map.fetch(directives, :if) do
        {:ok, condition} when is_list(condition) -> [quote(do: !!unquote(condition))]
        {:ok, condition} -> [condition]
        :error -> []
      end

    case directives do
      %{key: {key, location}} ->
        quote do
          GPUI.Template.__keyed__(
            for unquote(generator), unquote_splicing(filters) do
              {unquote(key), fn unquote(@key_var) -> unquote(ast) end}
            end,
            unquote(location)
          )
        end

      _unkeyed ->
        quote(do: for(unquote(generator), unquote_splicing(filters), do: unquote(ast)))
    end
  end

  defp apply_directives(ast, _none), do: ast

  defp component_call(:remote_component, name, attrs, children, slots, caller) do
    {module, function} = remote_component_target(name, caller)

    quote do
      unquote(module).unquote(function)(
        GPUI.Template.Component.assigns(
          unquote(compile_attrs(attrs, caller)),
          List.flatten(unquote(children)),
          unquote(slots)
        )
      )
    end
  end

  defp component_call(:local_component, name, attrs, children, slots, caller) do
    function = compile_time_atom(name)
    module = caller.module

    quote do
      unquote(module).unquote(function)(
        GPUI.Template.Component.assigns(
          unquote(compile_attrs(attrs, caller)),
          List.flatten(unquote(children)),
          unquote(slots)
        )
      )
    end
  end

  # A slot entry with `:if`, `:else` or `:for` contributes zero or more entries, so the
  # list is flattened at runtime only then.
  defp compile_slots(slots, caller) do
    entries =
      Enum.map(slots, fn slot ->
        {name, attrs, children} = slot_parts(slot)

        with {_name, _value, meta} <- List.keyfind(attrs, ":key", 0) do
          directive_error!(meta, caller, ":key is not supported on slot entries")
        end

        {directives, attrs} = split_directives(name, attrs, caller)

        entry =
          quote do
            {unquote(compile_time_atom(name)),
             %GPUI.Template.Component.Slot{
               attrs: unquote(compile_attrs(attrs, caller)),
               children: List.flatten(unquote(compile_children(children, caller)))
             }}
          end

        {directives, entry}
      end)

    if Enum.any?(entries, fn {directives, _entry} -> directives != %{} end),
      do: quote(do: List.flatten(unquote(chain_else(entries, caller)))),
      else: Enum.map(entries, &elem(&1, 1))
  end

  defp slot_parts({:block, :slot, name, attrs, children, _open_meta, _close_meta}),
    do: {name, attrs, children}

  defp slot_parts({:self_close, :slot, name, attrs, _meta}), do: {name, attrs, []}

  defp remote_component_target(name, caller) do
    parts = String.split(name, ".")
    last = List.last(parts)

    if function_name?(last) and match?([_, _ | _], parts) do
      module = parts |> Enum.drop(-1) |> expand_component_module(caller)
      {module, compile_time_atom(last)}
    else
      {expand_component_module(parts, caller), :render}
    end
  end

  defp expand_component_module(parts, caller) do
    parts
    |> Enum.map(&compile_time_atom/1)
    |> then(&{:__aliases__, [], &1})
    |> Macro.expand(caller)
  end

  defp slot_node?({:self_close, :slot, _name, _attrs, _meta}), do: true
  defp slot_node?({:block, :slot, _name, _attrs, _children, _open_meta, _close_meta}), do: true
  defp slot_node?(_node), do: false

  defp function_name?(<<first, _rest::binary>>), do: first in ?a..?z or first == ?_
  defp function_name?(""), do: false

  defp tag_atom(name, caller, meta) do
    case Map.fetch(@primitive_tag_lookup, name) do
      {:ok, tag} ->
        tag

      :error ->
        description =
          if String.starts_with?(name, "ui_") do
            "native component tag <#{name}> is internal; use #{component_builder(name)}"
          else
            "unsupported GPUI tag <#{name}>"
          end

        raise CompileError,
          file: caller.file,
          line: meta_line(meta, caller.line),
          description: description
    end
  end

  defp component_builder("ui_" <> name) when name in ~w(popover tooltip dialog dropdown_menu),
    do: "<GPUI.UI.Overlay.#{name}>"

  defp component_builder("ui_" <> name)
       when name in ~w(popover_trigger popover_content tooltip_trigger dialog_trigger dialog_content dropdown_menu_trigger dropdown_menu_item),
       do: "the corresponding GPUI.UI.Overlay builder"

  defp component_builder("ui_" <> name), do: "<GPUI.UI.#{name}>"

  defp attr_atom("class"), do: :class
  defp attr_atom("label"), do: :label
  defp attr_atom("phx-change"), do: :"phx-change"
  defp attr_atom("phx-click"), do: :"phx-click"
  defp attr_atom("raster"), do: :raster
  defp attr_atom("title"), do: :title
  defp attr_atom("value"), do: :value
  defp attr_atom(name), do: compile_time_atom(name)

  defp compile_time_atom(name) when is_binary(name) do
    if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_?!-]*$/, name) do
      :erlang.binary_to_atom(name, :utf8)
    else
      raise ArgumentError, "invalid GPUI identifier #{inspect(name)}"
    end
  end

  defp compile_attrs(attrs, caller) do
    validate_unique_attrs!(attrs, caller)

    for {":" <> _ = name, _value, meta} <- attrs do
      directive_error!(
        meta,
        caller,
        "unknown GPUI template directive #{name}; supported: :if, :else, :for and :key"
      )
    end

    attrs
    |> Enum.map(fn {name, value, _meta} ->
      {attr_atom(to_string(name)), compile_attr_value(value)}
    end)
    |> normalize_class_attr()
  end

  defp validate_unique_attrs!(attrs, caller) do
    attrs
    |> Enum.group_by(fn {name, _value, _meta} -> to_string(name) end)
    |> Enum.each(fn
      {_name, [_attr]} ->
        :ok

      {name, [_first, {_name, _value, meta} | _rest]} ->
        raise CompileError,
          file: caller.file,
          line: meta_line(meta, caller.line),
          description: "duplicate GPUI attribute #{inspect(name)}"
    end)
  end

  defp meta_line(%{line: line}, _fallback) when is_integer(line), do: line
  defp meta_line(meta, fallback) when is_list(meta), do: Keyword.get(meta, :line, fallback)
  defp meta_line(_meta, fallback), do: fallback

  defp normalize_class_attr(attrs) do
    case Keyword.fetch(attrs, :class) do
      {:ok, class} when is_binary(class) ->
        %{style: style, unknown: unknown} = GPUI.Tailwind.normalize(class)
        :ok = GPUI.Tailwind.handle_unknown!(unknown)

        attrs
        |> Keyword.delete(:class)
        |> put_style_attr(style)
        |> put_unknown_class_attr(unknown)

      _other ->
        attrs
    end
  end

  defp put_style_attr(attrs, []), do: attrs

  # Maps and tuples of more than two elements are not literal quoted expressions, so the
  # normalized style is escaped before it joins the attributes' AST.
  defp put_style_attr(attrs, style) do
    case Keyword.fetch(attrs, :style) do
      :error ->
        Keyword.put(attrs, :style, Macro.escape(style))

      {:ok, existing} when is_list(existing) ->
        Keyword.put(attrs, :style, Keyword.merge(existing, Macro.escape(style)))

      {:ok, existing} ->
        merged =
          quote do
            Keyword.merge(unquote(existing), unquote(Macro.escape(style)))
          end

        Keyword.put(attrs, :style, merged)
    end
  end

  defp put_unknown_class_attr(attrs, []), do: attrs

  defp put_unknown_class_attr(attrs, unknown),
    do: Keyword.put(attrs, :class, Enum.join(unknown, " "))

  defp compile_attr_value({:string, value, _meta}), do: value
  defp compile_attr_value({:quoted, ast}), do: ast

  defp compile_attr_value({:expr, expr, meta}) do
    Code.string_to_quoted!(expr, line: meta.line, column: meta.column)
  end

  defp blank_text?({:text, text, _meta}), do: String.trim(text) == ""
  defp blank_text?(_node), do: false
end
