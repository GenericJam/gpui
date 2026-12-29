defmodule GPUI.Tailwind do
  @moduledoc """
  Small Tailwind-compatible class normalizer for GPUI element styles.

  This intentionally starts with a constrained subset that maps cleanly to GPUI.
  Unknown classes are preserved under `:class` by callers and handled according
  to the `:unknown_classes` application setting: `:warn` (the development
  default), `:error`, or `:keep`.

  State variants build the `states` style (`GPUI.StateStyle`): `hover:`, `active:`,
  `focus:`, `focus-visible:`, `focus-within:`, `group-hover:` and `group-active:`, with
  `group` marking the group (`group/name` and `group-hover/name:` for a named one). A
  variant takes one paint class (`bg-*`, `text-<colour>`, `border-<colour>`, `opacity-*`,
  `visible`, `invisible`); anything else in a variant is an unsupported class.
  """

  alias GPUI.StateStyle

  @cache_table __MODULE__.Cache
  @cache_limit 4_096
  @spacing_unit 4.0

  @text_sizes %{
    "xs" => 12.0,
    "sm" => 14.0,
    "base" => 16.0,
    "lg" => 18.0,
    "xl" => 20.0,
    "2xl" => 24.0,
    "3xl" => 30.0
  }

  @line_heights %{
    "none" => 16.0,
    "tight" => 20.0,
    "snug" => 22.0,
    "normal" => 24.0,
    "relaxed" => 26.0,
    "loose" => 32.0
  }

  @state_variants %{
    "hover" => :hover,
    "active" => :active,
    "focus" => :focus,
    "focus-visible" => :focus_visible,
    "focus-within" => :focus_within,
    "group-hover" => :group_hover,
    "group-active" => :group_active
  }

  @type result :: %{style: keyword(), unknown: [String.t()]}

  @spec normalize(String.t() | [String.t()] | nil) :: result()
  def normalize(nil), do: %{style: [], unknown: []}

  def normalize(classes) when is_list(classes) do
    classes
    |> Enum.join(" ")
    |> normalize()
  end

  def normalize(classes) when is_binary(classes) do
    case cached(classes) do
      {:ok, result} -> result
      :error -> cache(classes, normalize_binary(classes))
    end
  end

  @doc "Applies the configured warning or error policy to unsupported classes."
  @spec handle_unknown!([String.t()]) :: :ok
  def handle_unknown!([]), do: :ok

  def handle_unknown!(classes) when is_list(classes) do
    case Application.get_env(:gpui, :unknown_classes, default_unknown_class_policy()) do
      :keep ->
        :ok

      :warn ->
        require Logger
        Logger.warning(unknown_message(classes))

      :error ->
        raise ArgumentError, unknown_message(classes)

      policy ->
        raise ArgumentError,
              "expected :gpui, :unknown_classes to be :keep, :warn, or :error; got: #{inspect(policy)}"
    end
  end

  defp unknown_message(classes) do
    message = ["unsupported GPUI classes: ", Enum.intersperse(classes, ", ")]

    if Enum.any?(classes, &String.contains?(&1, ":")) do
      IO.iodata_to_binary([message | state_variant_hint()])
    else
      IO.iodata_to_binary(message)
    end
  end

  defp state_variant_hint do
    variants = Enum.map(StateStyle.states(), &[StateStyle.variant(&1), ":"])

    [
      " (a state variant (",
      Enum.intersperse(variants, ", "),
      ") takes one class that only paints: bg-*, text-<colour>, border-<colour>, opacity-*, ",
      "visible or invisible, setting ",
      Enum.intersperse(Enum.map(StateStyle.properties(), &Atom.to_string/1), ", "),
      "; an element follows one group per group state)"
    ]
  end

  defp default_unknown_class_policy do
    if Code.ensure_loaded?(Mix) and Mix.env() == :dev, do: :warn, else: :keep
  end

  defp cached(classes) do
    table = ensure_cache()

    case :ets.lookup(table, classes) do
      [{^classes, result}] -> {:ok, result}
      [] -> :error
    end
  end

  defp cache(classes, result) do
    table = ensure_cache()
    if :ets.info(table, :size) < @cache_limit, do: :ets.insert(table, {classes, result})
    result
  end

  defp ensure_cache do
    case :ets.whereis(@cache_table) do
      :undefined -> new_cache()
      table -> table
    end
  end

  # A table goes when the process that created it exits, and the first caller is often a
  # short-lived one (a test, a runtime that stops): another process could look it up
  # just as it went (`:ets.lookup` badarg mid-render). The table gets a process of its own
  # that lives as long as the VM; hibernated, nothing of this module stays on its stack,
  # so reloading the module doesn't kill it.
  defp new_cache do
    caller = self()
    ref = make_ref()

    spawn(fn ->
      created =
        try do
          :ets.new(@cache_table, [:named_table, :set, :public, read_concurrency: true])
        rescue
          # Another caller's owner made it first.
          ArgumentError -> nil
        end

      send(caller, {ref, :ready})
      if created, do: Process.hibernate(Process, :sleep, [:infinity])
    end)

    receive do
      {^ref, :ready} -> :ets.whereis(@cache_table)
    end
  end

  defp normalize_binary(classes) do
    classes
    |> String.split(~r/\s+/, trim: true)
    |> Enum.reduce(%{style: [], unknown: []}, &normalize_token/2)
    |> Map.update!(:style, &Enum.reverse/1)
    |> Map.update!(:unknown, &Enum.reverse/1)
  end

  defp normalize_token(class, acc) do
    case String.split(class, ":", parts: 2) do
      [variant, inner] -> state_class(acc, class, variant, inner)
      [_plain] -> normalize_class(class, acc)
    end
  end

  defp state_class(acc, class, variant, inner) do
    with {:ok, state} <- state_variant(variant),
         {:ok, refinement} <- state_refinement(inner),
         {:ok, states} <- put_state(Keyword.get(acc.style, :states, %{}), state, refinement) do
      put_style(acc, :states, states)
    else
      :error -> unknown(acc, class)
    end
  end

  defp state_variant("group-hover/" <> name), do: named_group(:group_hover, name)
  defp state_variant("group-active/" <> name), do: named_group(:group_active, name)
  defp state_variant(variant), do: Map.fetch(@state_variants, variant)

  defp named_group(state, name),
    do: if(StateStyle.group_name?(name), do: {:ok, {state, name}}, else: :error)

  # A variant's class, normalized alone: it must set paint properties only.
  defp state_refinement(class) do
    case normalize_class(class, %{style: [], unknown: []}) do
      %{style: [_ | _] = style, unknown: []} ->
        if Keyword.keys(style) -- StateStyle.properties() == [],
          do: {:ok, Map.new(style)},
          else: :error

      _other ->
        :error
    end
  end

  # gpui follows one group per group state, so a second group for it is refused.
  defp put_state(states, state, refinement) do
    kind = group_kind(state)

    if kind && Enum.any?(Map.keys(states), &(&1 != state and group_kind(&1) == kind)) do
      :error
    else
      {:ok, Map.update(states, state, refinement, &Map.merge(&1, refinement))}
    end
  end

  defp group_kind({kind, _name}), do: kind
  defp group_kind(kind) when kind in [:group_hover, :group_active], do: kind
  defp group_kind(_state), do: nil

  defp normalize_class("group", acc), do: put_style(acc, :group, true)

  defp normalize_class("group/" <> name = class, acc) do
    if StateStyle.group_name?(name), do: put_style(acc, :group, name), else: unknown(acc, class)
  end

  defp normalize_class("visible", acc), do: put_style(acc, :visibility, :visible)
  defp normalize_class("invisible", acc), do: put_style(acc, :visibility, :hidden)
  defp normalize_class("relative", acc), do: put_style(acc, :position, :relative)
  defp normalize_class("absolute", acc), do: put_style(acc, :position, :absolute)
  defp normalize_class("flex-1", acc), do: put_style(acc, :flex, :one)
  defp normalize_class("flex-auto", acc), do: put_style(acc, :flex, :auto)
  defp normalize_class("flex-initial", acc), do: put_style(acc, :flex, :initial)
  defp normalize_class("flex-none", acc), do: put_style(acc, :flex, :none)
  defp normalize_class("flex", acc), do: put_style(acc, :display, :flex)
  defp normalize_class("block", acc), do: put_style(acc, :display, :block)
  defp normalize_class("grid", acc), do: put_style(acc, :display, :grid)
  defp normalize_class("hidden", acc), do: put_style(acc, :display, :none)
  defp normalize_class("flex-col", acc), do: put_style(acc, :flex_direction, :column)

  defp normalize_class("flex-col-reverse", acc),
    do: put_style(acc, :flex_direction, :column_reverse)

  defp normalize_class("flex-row", acc), do: put_style(acc, :flex_direction, :row)
  defp normalize_class("flex-row-reverse", acc), do: put_style(acc, :flex_direction, :row_reverse)
  defp normalize_class("flex-wrap", acc), do: put_style(acc, :flex_wrap, :wrap)
  defp normalize_class("flex-wrap-reverse", acc), do: put_style(acc, :flex_wrap, :wrap_reverse)
  defp normalize_class("flex-nowrap", acc), do: put_style(acc, :flex_wrap, :nowrap)
  defp normalize_class("basis-auto", acc), do: put_style(acc, :flex_basis, :auto)
  defp normalize_class("basis-" <> value, acc), do: length_value(acc, :flex_basis, value)
  defp normalize_class("grow", acc), do: put_style(acc, :flex_grow, 1.0)
  defp normalize_class("grow-0", acc), do: put_style(acc, :flex_grow, 0.0)
  defp normalize_class("shrink", acc), do: put_style(acc, :flex_shrink, 1.0)
  defp normalize_class("shrink-0", acc), do: put_style(acc, :flex_shrink, 0.0)
  defp normalize_class("items-center", acc), do: put_style(acc, :align_items, :center)
  defp normalize_class("items-start", acc), do: put_style(acc, :align_items, :start)
  defp normalize_class("items-end", acc), do: put_style(acc, :align_items, :end)
  defp normalize_class("items-baseline", acc), do: put_style(acc, :align_items, :baseline)
  defp normalize_class("items-stretch", acc), do: put_style(acc, :align_items, :stretch)
  defp normalize_class("justify-center", acc), do: put_style(acc, :justify_content, :center)
  defp normalize_class("justify-start", acc), do: put_style(acc, :justify_content, :start)
  defp normalize_class("justify-end", acc), do: put_style(acc, :justify_content, :end)
  defp normalize_class("justify-between", acc), do: put_style(acc, :justify_content, :between)
  defp normalize_class("justify-around", acc), do: put_style(acc, :justify_content, :around)
  defp normalize_class("justify-evenly", acc), do: put_style(acc, :justify_content, :evenly)
  defp normalize_class("overflow-hidden", acc), do: put_style(acc, :overflow, :hidden)
  defp normalize_class("whitespace-normal", acc), do: put_style(acc, :white_space, :normal)
  defp normalize_class("whitespace-nowrap", acc), do: put_style(acc, :white_space, :nowrap)
  defp normalize_class("text-ellipsis", acc), do: put_style(acc, :text_overflow, :ellipsis)
  defp normalize_class("text-left", acc), do: put_style(acc, :text_align, :left)
  defp normalize_class("text-center", acc), do: put_style(acc, :text_align, :center)
  defp normalize_class("text-right", acc), do: put_style(acc, :text_align, :right)
  defp normalize_class("truncate", acc), do: put_style(acc, :truncate, true)
  defp normalize_class("cursor-default", acc), do: put_style(acc, :cursor, :default)
  defp normalize_class("cursor-pointer", acc), do: put_style(acc, :cursor, :pointer)
  defp normalize_class("cursor-text", acc), do: put_style(acc, :cursor, :text)
  defp normalize_class("cursor-move", acc), do: put_style(acc, :cursor, :move)
  defp normalize_class("cursor-not-allowed", acc), do: put_style(acc, :cursor, :not_allowed)
  defp normalize_class("font-light", acc), do: put_style(acc, :font_weight, :light)
  defp normalize_class("font-normal", acc), do: put_style(acc, :font_weight, :normal)
  defp normalize_class("font-medium", acc), do: put_style(acc, :font_weight, :medium)
  defp normalize_class("font-semibold", acc), do: put_style(acc, :font_weight, :semibold)
  defp normalize_class("font-bold", acc), do: put_style(acc, :font_weight, :bold)
  defp normalize_class("font-extrabold", acc), do: put_style(acc, :font_weight, :extra_bold)
  defp normalize_class("font-black", acc), do: put_style(acc, :font_weight, :black)

  defp normalize_class("tabular-nums", acc),
    do: put_style(acc, :font_variant_numeric, :tabular_nums)

  defp normalize_class("normal-nums", acc), do: put_style(acc, :font_variant_numeric, :normal)
  defp normalize_class("shadow-none", acc), do: put_style(acc, :shadow, :none)
  defp normalize_class("border", acc), do: put_style(acc, :border_width, {:px, 1.0})

  defp normalize_class("border-" <> width, acc) when width in ["0", "2", "4", "8"],
    do: put_style(acc, :border_width, {:px, String.to_integer(width) / 1})

  defp normalize_class("border-" <> color, acc), do: color(acc, :border_color, color, "border-")

  defp normalize_class("rounded" <> suffix = class, acc) do
    radius =
      if suffix == "",
        do: {:ok, {:px, 4.0}},
        else: rounded_radius(String.trim_leading(suffix, "-"))

    case radius do
      {:ok, value} -> put_style(acc, :border_radius, value)
      :error -> unknown(acc, class)
    end
  end

  defp normalize_class("inset-auto", acc), do: put_style(acc, :inset, :auto)
  defp normalize_class("inset-x-auto", acc), do: put_style(acc, :inset_x, :auto)
  defp normalize_class("inset-y-auto", acc), do: put_style(acc, :inset_y, :auto)
  defp normalize_class("top-auto", acc), do: put_style(acc, :top, :auto)
  defp normalize_class("right-auto", acc), do: put_style(acc, :right, :auto)
  defp normalize_class("bottom-auto", acc), do: put_style(acc, :bottom, :auto)
  defp normalize_class("left-auto", acc), do: put_style(acc, :left, :auto)

  defp normalize_class("-inset-x-" <> value, acc),
    do: position_length(acc, :inset_x, "-" <> value)

  defp normalize_class("-inset-y-" <> value, acc),
    do: position_length(acc, :inset_y, "-" <> value)

  defp normalize_class("-inset-" <> value, acc), do: position_length(acc, :inset, "-" <> value)
  defp normalize_class("-top-" <> value, acc), do: position_length(acc, :top, "-" <> value)
  defp normalize_class("-right-" <> value, acc), do: position_length(acc, :right, "-" <> value)
  defp normalize_class("-bottom-" <> value, acc), do: position_length(acc, :bottom, "-" <> value)
  defp normalize_class("-left-" <> value, acc), do: position_length(acc, :left, "-" <> value)
  defp normalize_class("inset-x-" <> value, acc), do: position_length(acc, :inset_x, value)
  defp normalize_class("inset-y-" <> value, acc), do: position_length(acc, :inset_y, value)
  defp normalize_class("inset-" <> value, acc), do: position_length(acc, :inset, value)
  defp normalize_class("top-" <> value, acc), do: position_length(acc, :top, value)
  defp normalize_class("right-" <> value, acc), do: position_length(acc, :right, value)
  defp normalize_class("bottom-" <> value, acc), do: position_length(acc, :bottom, value)
  defp normalize_class("left-" <> value, acc), do: position_length(acc, :left, value)
  defp normalize_class("gap-x-" <> value, acc), do: spacing(acc, :gap_x, value)
  defp normalize_class("gap-y-" <> value, acc), do: spacing(acc, :gap_y, value)
  defp normalize_class("gap-" <> value, acc), do: spacing(acc, :gap, value)
  defp normalize_class("p-" <> value, acc), do: spacing(acc, :padding, value)
  defp normalize_class("px-" <> value, acc), do: spacing(acc, :padding_x, value)
  defp normalize_class("py-" <> value, acc), do: spacing(acc, :padding_y, value)
  defp normalize_class("pt-" <> value, acc), do: spacing(acc, :padding_top, value)
  defp normalize_class("pr-" <> value, acc), do: spacing(acc, :padding_right, value)
  defp normalize_class("pb-" <> value, acc), do: spacing(acc, :padding_bottom, value)
  defp normalize_class("pl-" <> value, acc), do: spacing(acc, :padding_left, value)
  defp normalize_class("m-" <> value, acc), do: spacing(acc, :margin, value)
  defp normalize_class("mx-" <> value, acc), do: spacing(acc, :margin_x, value)
  defp normalize_class("my-" <> value, acc), do: spacing(acc, :margin_y, value)
  defp normalize_class("mt-" <> value, acc), do: spacing(acc, :margin_top, value)
  defp normalize_class("mr-" <> value, acc), do: spacing(acc, :margin_right, value)
  defp normalize_class("mb-" <> value, acc), do: spacing(acc, :margin_bottom, value)
  defp normalize_class("ml-" <> value, acc), do: spacing(acc, :margin_left, value)
  defp normalize_class("w-" <> value, acc), do: length_value(acc, :width, value)
  defp normalize_class("h-" <> value, acc), do: length_value(acc, :height, value)
  defp normalize_class("min-w-" <> value, acc), do: length_value(acc, :min_width, value)
  defp normalize_class("max-w-" <> value, acc), do: length_value(acc, :max_width, value)
  defp normalize_class("min-h-" <> value, acc), do: length_value(acc, :min_height, value)
  defp normalize_class("max-h-" <> value, acc), do: length_value(acc, :max_height, value)

  defp normalize_class("size-" <> value, acc) do
    case parse_length(value) do
      {:ok, length} -> acc |> put_style(:width, length) |> put_style(:height, length)
      :error -> unknown(acc, "size-#{value}")
    end
  end

  defp normalize_class("bg-" <> color, acc), do: color(acc, :background, color, "bg-")
  defp normalize_class("text-" <> size_or_color, acc), do: text(size_or_color, acc)
  defp normalize_class("leading-" <> value, acc), do: line_height(value, acc)
  defp normalize_class("opacity-" <> value, acc), do: opacity(value, acc)
  defp normalize_class(class, acc), do: unknown(acc, class)

  defp text(value, acc) do
    cond do
      Map.has_key?(@text_sizes, value) ->
        put_style(acc, :font_size, {:px, Map.fetch!(@text_sizes, value)})

      match?({:ok, _value}, parse_arbitrary_px(value)) ->
        {:ok, px} = parse_arbitrary_px(value)
        put_style(acc, :font_size, {:px, px})

      true ->
        color(acc, :color, value, "text-")
    end
  end

  defp line_height(value, acc) do
    case {Map.fetch(@line_heights, value), parse_arbitrary_px(value)} do
      {{:ok, px}, _arbitrary} -> put_style(acc, :line_height, {:px, px})
      {:error, {:ok, px}} -> put_style(acc, :line_height, {:px, px})
      {:error, :error} -> unknown(acc, "leading-#{value}")
    end
  end

  defp opacity("[" <> _rest = value, acc) do
    case parse_arbitrary_number(value) do
      {:ok, opacity} when opacity >= 0.0 and opacity <= 1.0 ->
        put_style(acc, :opacity, opacity)

      _other ->
        unknown(acc, "opacity-#{value}")
    end
  end

  defp opacity(value, acc) do
    case Integer.parse(value) do
      {opacity, ""} when opacity in 0..100 -> put_style(acc, :opacity, opacity / 100)
      _other -> unknown(acc, "opacity-#{value}")
    end
  end

  defp color(acc, key, value, prefix) do
    with {:ok, color_name, alpha} <- split_color_alpha(value),
         {:ok, color} <- fetch_color(color_name),
         {:ok, color} <- apply_color_alpha(color, alpha) do
      put_style(acc, key, color)
    else
      :error -> unknown(acc, prefix <> value)
    end
  end

  defp split_color_alpha(value) do
    case String.split(value, "/", parts: 2) do
      [color] -> {:ok, color, nil}
      [color, alpha] -> parse_color_alpha(color, alpha)
    end
  end

  defp parse_color_alpha(color, alpha) do
    case Integer.parse(alpha) do
      {percentage, ""} when percentage in 0..100 -> {:ok, color, percentage}
      _other -> :error
    end
  end

  defp fetch_color(value) do
    case GPUI.Tailwind.Palette.fetch(value) do
      {:ok, color} -> {:ok, color}
      :error -> parse_arbitrary_color(value)
    end
  end

  defp parse_arbitrary_color("[#" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [hex, ""] when byte_size(hex) in [3, 4, 6, 8] -> parse_hex_color(hex)
      _other -> :error
    end
  end

  defp parse_arbitrary_color(_value), do: :error

  defp parse_hex_color(hex) do
    expanded =
      case String.graphemes(hex) do
        [r, g, b] -> r <> r <> g <> g <> b <> b
        [r, g, b, a] -> r <> r <> g <> g <> b <> b <> a <> a
        _long_form -> hex
      end

    case Integer.parse(expanded, 16) do
      {value, ""} when byte_size(expanded) == 6 -> {:ok, {:rgb, value}}
      {value, ""} when byte_size(expanded) == 8 -> {:ok, {:rgba, value}}
      _other -> :error
    end
  end

  defp apply_color_alpha(color, nil), do: {:ok, color}

  defp apply_color_alpha({:rgb, rgb}, percentage),
    do: {:ok, {:rgba, Bitwise.bsl(rgb, 8) + alpha_channel(percentage)}}

  defp apply_color_alpha({:rgba, rgba}, percentage) do
    alpha = Bitwise.band(rgba, 0xFF)
    adjusted = round(alpha * percentage / 100)
    {:ok, {:rgba, Bitwise.band(rgba, 0xFFFFFF00) + adjusted}}
  end

  defp alpha_channel(percentage), do: round(255 * percentage / 100)

  defp spacing(acc, key, value) do
    case parse_spacing(value) do
      {:ok, px} -> put_style(acc, key, {:px, px})
      :error -> unknown(acc, class_name(key, value))
    end
  end

  defp position_length(acc, key, "-" <> value) do
    case parse_position_length(value) do
      {:ok, {:px, px}} -> put_style(acc, key, {:px, -px})
      {:ok, {:fraction, fraction}} -> put_style(acc, key, {:fraction, -fraction})
      _other -> unknown(acc, class_name(key, "-#{value}"))
    end
  end

  defp position_length(acc, key, value) do
    case parse_position_length(value) do
      {:ok, length} -> put_style(acc, key, length)
      :error -> unknown(acc, class_name(key, value))
    end
  end

  defp parse_position_length("full"), do: {:ok, :full}

  defp parse_position_length("[" <> _rest = value), do: parse_arbitrary_length(value)

  defp parse_position_length(value), do: parse_length(value)

  defp length_value(acc, key, value) do
    case parse_length(value) do
      {:ok, length} -> put_style(acc, key, length)
      :error -> unknown(acc, class_name(key, value))
    end
  end

  defp class_name(key, value) do
    prefix =
      %{
        inset: "inset",
        inset_x: "inset-x",
        inset_y: "inset-y",
        top: "top",
        right: "right",
        bottom: "bottom",
        left: "left",
        gap: "gap",
        gap_x: "gap-x",
        gap_y: "gap-y",
        padding: "p",
        padding_x: "px",
        padding_y: "py",
        padding_top: "pt",
        padding_right: "pr",
        padding_bottom: "pb",
        padding_left: "pl",
        margin: "m",
        margin_x: "mx",
        margin_y: "my",
        margin_top: "mt",
        margin_right: "mr",
        margin_bottom: "mb",
        margin_left: "ml",
        flex_basis: "basis",
        width: "w",
        height: "h",
        min_width: "min-w",
        max_width: "max-w",
        min_height: "min-h",
        max_height: "max-h"
      }
      |> Map.fetch!(key)

    "#{prefix}-#{value}"
  end

  defp parse_length("full"), do: {:ok, :full}

  defp parse_length("[" <> _rest = value), do: parse_arbitrary_length(value)

  defp parse_length(value) do
    case parse_fraction(value) do
      {:ok, fraction} -> {:ok, {:fraction, fraction}}
      :error -> parse_spacing_length(value)
    end
  end

  defp parse_arbitrary_length(value) do
    case parse_arbitrary(value) do
      {:ok, {:px, number}} -> {:ok, {:px, number}}
      {:ok, {:percent, percentage}} -> {:ok, {:fraction, percentage / 100}}
      :error -> :error
    end
  end

  defp parse_spacing_length(value) do
    case parse_spacing(value) do
      {:ok, px} -> {:ok, {:px, px}}
      :error -> :error
    end
  end

  defp parse_spacing(value) do
    case Float.parse(value) do
      {number, ""} when number >= 0.0 -> {:ok, number * @spacing_unit}
      _other -> parse_arbitrary_px(value)
    end
  end

  defp parse_fraction(value) do
    case String.split(value, "/", parts: 2) do
      [numerator, denominator] ->
        with {numerator, ""} <- Float.parse(numerator),
             {denominator, ""} when denominator > 0.0 <- Float.parse(denominator),
             fraction when fraction >= 0.0 and fraction <= 1.0 <- numerator / denominator do
          {:ok, fraction}
        else
          _other -> :error
        end

      _other ->
        :error
    end
  end

  defp parse_arbitrary_px(value) do
    case parse_arbitrary(value) do
      {:ok, {:px, px}} -> {:ok, px}
      _other -> :error
    end
  end

  defp parse_arbitrary_number("[" <> rest) do
    with value when value != rest <- String.trim_trailing(rest, "]"),
         {number, ""} <- Float.parse(value) do
      {:ok, number}
    else
      _other -> :error
    end
  end

  defp parse_arbitrary_number(_value), do: :error

  defp parse_arbitrary("[" <> rest) do
    case String.trim_trailing(rest, "]") do
      ^rest ->
        :error

      value ->
        cond do
          String.ends_with?(value, "px") -> parse_unit(value, "px", :px)
          String.ends_with?(value, "%") -> parse_unit(value, "%", :percent)
          true -> :error
        end
    end
  end

  defp parse_arbitrary(_value), do: :error

  defp parse_unit(value, suffix, unit) do
    value = String.trim_trailing(value, suffix)

    case Float.parse(value) do
      {number, ""} -> {:ok, {unit, number}}
      _other -> :error
    end
  end

  defp rounded_radius("[" <> _rest = value) do
    case parse_arbitrary_px(value) do
      {:ok, px} -> {:ok, {:px, px}}
      :error -> :error
    end
  end

  defp rounded_radius("none"), do: {:ok, {:px, 0.0}}
  defp rounded_radius("sm"), do: {:ok, {:px, 2.0}}
  defp rounded_radius("md"), do: {:ok, {:px, 6.0}}
  defp rounded_radius("lg"), do: {:ok, {:px, 8.0}}
  defp rounded_radius("full"), do: {:ok, :full}
  defp rounded_radius(value) when value in ["", "DEFAULT"], do: {:ok, {:px, 4.0}}
  defp rounded_radius(_value), do: :error

  defp put_style(acc, key, value),
    do: update_in(acc.style, &[{key, value} | Keyword.delete(&1, key)])

  defp unknown(acc, class), do: update_in(acc.unknown, &[class | &1])
end
