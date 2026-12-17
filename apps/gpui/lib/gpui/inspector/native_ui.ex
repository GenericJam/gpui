defmodule GPUI.Inspector.NativeUI do
  @moduledoc """
  What a display keeps, while inspection is on (`GPUI.Inspector.Server.enabled?/0`), so
  an agent can drive the parts of an application the operating system draws: the
  application menus and file dialogs.

    * Menus: the menus last installed, so `GPUI.Inspector.menus/2` can list them and
      `GPUI.Inspector.menu/3` can choose an item.
    * File dialogs: answers an agent queued (`GPUI.Inspector.file_chooser/3`). A
      `prompt_path` takes the oldest queued answer instead of opening a system dialog;
      with none queued, the system dialog opens as usual. `clear/1` drops answers no
      dialog used.

  Displays hold this state and implement `c:GPUI.Display.native_ui/2` with `describe/1`,
  `queue/2` and `clear/1`; the functions here are pure.
  """

  defstruct menus: [], queued: []

  @typedoc "Chosen paths, or `:cancel`."
  @type answer :: [String.t()] | :cancel

  @type t :: %__MODULE__{menus: [map()], queued: [answer()]}

  @doc "Empty state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Records the menus installed with `set_menus` lines (`menu<TAB>Name`,
  `item<TAB>Label<TAB>command<TAB>shortcut`, `separator`).
  """
  @spec put_menus(t(), [String.t()]) :: t()
  def put_menus(state, lines) do
    menus =
      Enum.reduce(lines, [], fn line, menus ->
        case String.split(line, "\t") do
          ["menu", name] ->
            [%{name: name, items: []} | menus]

          ["separator"] ->
            menus

          ["item", label, command, shortcut] ->
            [menu | rest] = menus
            item = %{label: label, command: command, shortcut: blank_nil(shortcut)}
            [%{menu | items: [item | menu.items]} | rest]
        end
      end)
      |> Enum.map(&%{&1 | items: Enum.reverse(&1.items)})
      |> Enum.reverse()

    %{state | menus: menus}
  end

  defp blank_nil(""), do: nil
  defp blank_nil(text), do: text

  @doc """
  An application asked for a file dialog: `{:answer, value, state}` with the oldest queued
  answer's event value (a list of paths, or nil when cancelled), or `:system_dialog` when
  nothing is queued and the system dialog should open.
  """
  @spec prompt(t()) :: {:answer, [String.t()] | nil, t()} | :system_dialog
  def prompt(%{queued: [answer | rest]} = state),
    do: {:answer, value(answer), %{state | queued: rest}}

  def prompt(_state), do: :system_dialog

  @doc "Queues an agent's answer for the next file dialog."
  @spec queue(t(), answer()) :: t()
  def queue(state, answer), do: %{state | queued: state.queued ++ [answer]}

  @doc "Drops every queued answer, so the next file dialog is the system's again."
  @spec clear(t()) :: t()
  def clear(state), do: %{state | queued: []}

  @doc "The event a prompt's answer becomes: what the system dialog would have sent."
  @spec event(map(), [String.t()] | nil) :: map()
  def event(request, value),
    do: %{type: :change, window_id: request.window_id, event: request.event, value: value}

  @doc "Menus and queued answers."
  @spec describe(t()) :: map()
  def describe(state), do: %{menus: state.menus, queued: Enum.map(state.queued, &value/1)}

  defp value(:cancel), do: nil
  defp value(paths) when is_list(paths), do: paths
end
