defmodule GPUI.Inspector.NativeUI do
  @moduledoc """
  What a display keeps, while inspection is on (`GPUI.Inspector.Server.enabled?/0`), so
  an agent can drive the parts of an application the operating system draws (the
  application menus and file dialogs) and see what it handed to the system to open.

    * Menus: the menus last installed, so `GPUI.Inspector.menus/2` can list them and
      `GPUI.Inspector.menu/3` can choose an item.
    * File dialogs: answers an agent queued (`GPUI.Inspector.file_chooser/3`). A
      `prompt_path` takes the oldest queued answer instead of opening a system dialog;
      with none queued, the system dialog opens as usual. `clear/1` drops answers no
      dialog used.
    * Opened: the URLs and paths the application asked the system to open or reveal, in
      order, the last 100 only (`GPUI.Inspector.opened/2`). A headless application
      hands none of them to the system, so this is the only place they show up.

  Displays hold this state and implement `c:GPUI.Display.native_ui/2` with `describe/1`,
  `queue/2`, `clear/1` and `take_opened/1`; the functions here are pure.
  """

  @opened_limit 100

  # `opened` is newest first, at most `@opened_limit` long.
  defstruct menus: [], queued: [], opened: []

  @typedoc "Chosen paths, or `:cancel`."
  @type answer :: [String.t()] | :cancel

  @typedoc """
  What the application asked the system for: `:url` to open a URL with its handler,
  `:path` to open a file or folder with its default application, `:reveal` to show a path
  in the file manager.
  """
  @type opened :: %{kind: :url | :path | :reveal, target: String.t()}

  @type t :: %__MODULE__{menus: [map()], queued: [answer()], opened: [opened()]}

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

  @doc """
  Records that the application asked the system to open or reveal `target`, keeping
  the last #{@opened_limit}.
  """
  @spec record_opened(t(), :url | :path | :reveal, String.t()) :: t()
  def record_opened(state, kind, target) when kind in [:url, :path, :reveal],
    do: %{
      state
      | opened: [%{kind: kind, target: target} | Enum.take(state.opened, @opened_limit - 1)]
    }

  @doc "What was opened (the last #{@opened_limit}, oldest first), and the state with none recorded."
  @spec take_opened(t()) :: {[opened()], t()}
  def take_opened(state), do: {Enum.reverse(state.opened), %{state | opened: []}}

  @doc "Menus, queued answers and what was opened (oldest first)."
  @spec describe(t()) :: map()
  def describe(state),
    do: %{
      menus: state.menus,
      queued: Enum.map(state.queued, &value/1),
      opened: Enum.reverse(state.opened)
    }

  defp value(:cancel), do: nil
  defp value(paths) when is_list(paths), do: paths
end
