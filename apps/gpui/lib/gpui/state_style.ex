defmodule GPUI.StateStyle do
  @moduledoc """
  State styles: how a container paints while it is hovered, pressed or focused, or while
  a group around it is hovered or pressed.

  They are the `states` style, which Tailwind variants (`hover:bg-blue-50`) build and the
  style keyword accepts directly. Its value maps each state to the paint it takes on:

      style: [
        background: {:rgb, 0xFFFFFF},
        states: %{
          hover: %{background: {:rgb, 0xF1F5F9}},
          active: %{background: {:rgb, 0xE2E8F0}},
          focus_visible: %{border_color: {:rgb, 0x2563EB}}
        }
      ]

  States: `:hover`, `:active` (pressed), `:focus`, `:focus_visible` (focused from the
  keyboard), `:focus_within` (it or something inside it is focused), and `:group_hover` /
  `:group_active` (the nearest ancestor marked `group: true` is hovered / pressed), or
  `{:group_hover, name}` / `{:group_active, name}` for the nearest marked `group: name`.
  An element follows one group for each of `group_hover` and `group_active`.

  Only paint that moves nothing is allowed in a state: `background`, `color` (text, which
  the text inside inherits), `border_color`, `opacity` (0 to 1) and `visibility`
  (`:visible` or `:hidden`; a hidden element keeps its place in the layout).

  The native renderer applies them through gpui's own interaction styles, on containers
  (`div`, `button`, `scroll` and the other container tags). `focus`, `focus_visible` and
  `focus_within` hold where gpui tracks focus: an element that takes focus (a control that
  answers `phx-click` with a button-like role, or one with a focus contract) and, for
  `focus_within`, any container.
  """

  @states [:hover, :active, :focus, :focus_visible, :focus_within, :group_hover, :group_active]
  @properties [:background, :color, :border_color, :opacity, :visibility]

  @typedoc "A state: see the module documentation."
  @type state ::
          :hover
          | :active
          | :focus
          | :focus_visible
          | :focus_within
          | :group_hover
          | :group_active
          | {:group_hover | :group_active, String.t()}

  @typedoc "What a state paints: a map of `properties/0`."
  @type refinement :: %{optional(atom()) => term()}

  @typedoc "The `states` style."
  @type t :: %{state() => refinement()}

  @doc "The states, as keys of the `states` style (named groups add their name)."
  @spec states() :: [atom()]
  def states, do: @states

  @doc "The paint properties a state may set."
  @spec properties() :: [atom()]
  def properties, do: @properties

  @doc """
  The state's Tailwind variant: `:focus_visible` is `"focus-visible"`,
  `{:group_hover, "row"}` is `"group-hover/row"`.
  """
  @spec variant(state()) :: String.t()
  def variant({state, group}), do: "#{variant(state)}/#{group}"

  def variant(state) when state in @states,
    do: state |> Atom.to_string() |> String.replace("_", "-")

  @doc "Whether `name` can name a group: letters, digits, `_` and `-`, at most 64."
  @spec group_name?(term()) :: boolean()
  def group_name?(name), do: is_binary(name) and name =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/

  @doc """
  `states` as plain data for an agent: each state's variant to its paint, colours as
  `"#rrggbb"` (`"#rrggbbaa"` with alpha).
  """
  @spec describe(t() | nil) :: %{String.t() => %{atom() => term()}} | nil
  def describe(states) when is_map(states) and map_size(states) > 0 do
    Map.new(states, fn {state, refinement} ->
      {variant(state), Map.new(refinement, fn {key, value} -> {key, describe_value(value)} end)}
    end)
  end

  def describe(_none), do: nil

  defp describe_value({:rgb, rgb}), do: "#" <> hex(rgb, 6)
  defp describe_value({:rgba, rgba}), do: "#" <> hex(rgba, 8)
  defp describe_value(value), do: value

  defp hex(value, digits),
    do: value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(digits, "0")
end
