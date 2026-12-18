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
  node is rendered only when `expr` is truthy), `:for={pattern <- enumerable}` (the
  node is repeated per item; an `:if` on the same node filters the items) and, with
  `:for`, `:key={expr}` (each repeated node's `id`).
  """

  alias GPUI.Element
  alias Phoenix.LiveView.TagEngine.Parser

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
        line: Keyword.get(meta, :line, caller.line),
        tag_handler: GPUI.Template.Engine
      )

    case Enum.reject(nodes, &blank_text?/1) do
      [node] -> compile_node(node, caller)
      [] -> raise ArgumentError, "GPUI templates require one root element"
      _nodes -> raise ArgumentError, "GPUI templates require exactly one root element"
    end
  end

  @directives ~w(:if :for :key)

  defp compile_node({:block, type, name, attrs, children, open_meta, close_meta}, caller)
       when type in [:tag, :remote_component, :local_component] do
    {directives, attrs} = split_directives(attrs, caller)
    node = {:block, type, name, attrs, children, open_meta, close_meta}
    node |> compile_element(caller) |> apply_directives(directives)
  end

  defp compile_node({:self_close, type, name, attrs, meta}, caller)
       when type in [:tag, :remote_component, :local_component] do
    {directives, attrs} = split_directives(attrs, caller)

    {:self_close, type, name, attrs, meta}
    |> compile_element(caller)
    |> apply_directives(directives)
  end

  defp compile_node({:text, text, _meta}, _caller), do: text

  defp compile_node({:body_expr, expr, meta}, _caller) do
    Code.string_to_quoted!(expr, line: meta.line, column: meta.column)
  end

  defp compile_node({:eex, _type, expr, meta}, _caller) do
    Code.string_to_quoted!(expr, line: meta.line, column: meta.column)
  end

  defp compile_element({:block, :tag, name, attrs, children, open_meta, _close_meta}, caller) do
    quote do
      %Element{
        type: unquote(tag_atom(name, caller, open_meta)),
        attrs: unquote(compile_attrs(attrs, caller)),
        children:
          List.flatten(
            unquote(
              children
              |> Enum.reject(&blank_text?/1)
              |> Enum.map(&compile_node(&1, caller))
            )
          )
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
    children = Enum.reject(children, &blank_text?/1)
    {slots, children} = Enum.split_with(children, &slot_node?/1)
    children = Enum.map(children, &compile_node(&1, caller))
    component_call(component_type, name, attrs, children, compile_slots(slots, caller), caller)
  end

  defp compile_element({:self_close, component_type, name, attrs, _meta}, caller) do
    component_call(component_type, name, attrs, [], [], caller)
  end

  # Takes `:if`, `:for` and `:key` out of a node's attributes. `:key` becomes the node's
  # `id`, evaluated per item inside the comprehension.
  defp split_directives(attrs, caller) do
    validate_unique_attrs!(attrs, caller)

    {directives, attrs} =
      Enum.split_with(attrs, fn {name, _value, _meta} -> name in @directives end)

    directives = Map.new(directives, fn {name, value, meta} -> {name, {value, meta}} end)

    for {name, {value, meta}} <- directives, not match?({:expr, _expr, _meta}, value) do
      directive_error!(
        meta,
        caller,
        "#{name} expects an expression in braces, as in #{name}={...}"
      )
    end

    {directives, attrs} = key_as_id(directives, attrs, caller)
    {compile_directives(directives, caller), attrs}
  end

  defp key_as_id(%{":key" => {_value, meta}} = directives, _attrs, caller)
       when not is_map_key(directives, ":for"),
       do:
         directive_error!(
           meta,
           caller,
           ":key names the items of a :for; add :for={item <- items}"
         )

  defp key_as_id(%{":key" => {{:expr, expr, expr_meta}, meta}} = directives, attrs, caller) do
    if List.keymember?(attrs, "id", 0),
      do: directive_error!(meta, caller, ":key sets the element's id; give either :key or id")

    key = Code.string_to_quoted!(expr, line: expr_meta.line, column: expr_meta.column)
    id = quote(do: to_string(unquote(key)))
    {Map.delete(directives, ":key"), attrs ++ [{"id", {:quoted, id}, meta}]}
  end

  defp key_as_id(directives, attrs, _caller), do: {directives, attrs}

  defp compile_directives(directives, caller) do
    Map.new(directives, fn
      {":if", {{:expr, expr, meta}, _attr_meta}} ->
        {:if, Code.string_to_quoted!(expr, line: meta.line, column: meta.column)}

      {":for", {{:expr, expr, meta}, attr_meta}} ->
        {:for, generator!(expr, meta, attr_meta, caller)}
    end)
  end

  # `:for` takes exactly one generator: `pattern <- enumerable`.
  defp generator!(expr, meta, attr_meta, caller) do
    case Code.string_to_quoted!("[#{expr}]", line: meta.line, column: max(meta.column - 1, 1)) do
      [{:<-, _meta, [_pattern, _enumerable]} = generator] ->
        generator

      [_not_generator] ->
        directive_error!(
          attr_meta,
          caller,
          ":for expects a generator, as in :for={item <- items}; got: #{expr}"
        )

      _many ->
        directive_error!(
          attr_meta,
          caller,
          ":for takes one generator (item <- items); nest elements to repeat over several"
        )
    end
  end

  defp directive_error!(meta, caller, description) do
    raise CompileError,
      file: caller.file,
      line: meta_line(meta, caller.line),
      description: description
  end

  # `:for` repeats the node and an `:if` beside it filters the items; an `:if` alone
  # renders the node or nothing. Either way the parent flattens the result into its
  # children, so both read like a hand-written `for`/`if` spliced in with `{...}`.
  defp apply_directives(ast, %{for: generator, if: condition}),
    do: quote(do: for(unquote(generator), unquote(condition), do: unquote(ast)))

  defp apply_directives(ast, %{for: generator}),
    do: quote(do: for(unquote(generator), do: unquote(ast)))

  defp apply_directives(ast, %{if: condition}),
    do: quote(do: if(unquote(condition), do: unquote(ast), else: []))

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

  # A slot entry with `:if` or `:for` contributes zero or more entries, so the list is
  # flattened at runtime only then.
  defp compile_slots(slots, caller) do
    {entries, directives?} =
      Enum.map_reduce(slots, false, fn slot, directives? ->
        {name, attrs, children} = slot_parts(slot)

        with {_name, _value, meta} <- List.keyfind(attrs, ":key", 0) do
          directive_error!(meta, caller, ":key is not supported on slot entries")
        end

        {directives, attrs} = split_directives(attrs, caller)

        children =
          children
          |> Enum.reject(&blank_text?/1)
          |> Enum.map(&compile_node(&1, caller))

        entry =
          quote do
            {unquote(compile_time_atom(name)),
             %GPUI.Template.Component.Slot{
               attrs: unquote(compile_attrs(attrs, caller)),
               children: List.flatten(unquote(children))
             }}
          end

        {apply_directives(entry, directives), directives? or directives != %{}}
      end)

    if directives?, do: quote(do: List.flatten(unquote(entries))), else: entries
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
        "unknown GPUI template directive #{name}; supported: :if, :for and :key"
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

  defp put_style_attr(attrs, style) do
    case Keyword.fetch(attrs, :style) do
      :error ->
        Keyword.put(attrs, :style, style)

      {:ok, existing} when is_list(existing) ->
        Keyword.put(attrs, :style, Keyword.merge(existing, style))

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
