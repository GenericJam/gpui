defmodule GPUI.Command do
  @moduledoc """
  Declarative application command bound to a keyboard shortcut.

  Command IDs are the same non-empty event names used by buttons and menus.
  Shortcuts use `primary` for Command on macOS and Control elsewhere, with
  optional `ctrl`, `alt`, and `shift` modifiers, for example `primary-r` or
  `primary-shift-p`.

  A shortcut without `primary`, `ctrl`, or `alt` is a plain-key command, such
  as `r`, `delete`, or `shift-down`. Plain-key commands never fire while an
  editable text input has focus or after a focused control handled the key, so
  they cannot steal typing or control navigation. `space` and `enter` likewise
  stay with a focused button or other activatable control. `escape` still fires
  from a focused text input (it leaves the field's task, not its text).

  `priority: :window` makes the command win over a focused control: with a
  button, link or radio focused, `space` or `enter` runs the command and the
  control doesn't activate. A focused text input still types the key, and an
  open dialog keeps its keys. The default, `priority: :control`, leaves the key
  to the focused control.

      GPUI.Command.new("scan", "space", priority: :window)

  ## Held keys

  A key held down repeats at the operating system's key-repeat rate. `repeat:` says what
  the repeats do: `true` runs the command again for each one, with
  `value: %{repeat: true}` in the command event (the first press has no `value`), so the
  view can tell a press from a repeat; `false` runs it once per press and ignores the
  repeats (the key still belongs to the command while it is held).

  The default depends on the key. `space`, `enter` and `escape` activate or dismiss, as
  a focused button's Space or Enter does once per press however long it is held, so
  their commands run once per press: holding Space mustn't scan 47 pages, nor holding
  Escape close a stack of panels. Every other key repeats: arrows, `pageup`/`pagedown`,
  `delete`/`backspace` and shortcuts such as `primary-z` are navigation and editing that
  people hold down to repeat, as in a text editor or a list. Pass `repeat:` to choose
  otherwise:

      GPUI.Command.new("next_page", "right", repeat: false)
      GPUI.Command.new("zoom_in", "primary-enter", repeat: true)

  The key is one lowercase letter or digit, or one of `up`, `down`, `left`,
  `right`, `home`, `end`, `pageup`, `pagedown`, `delete`, `backspace`, `space`,
  `enter`, `escape`, and `f1` through `f12`.
  """

  @enforce_keys [:id, :shortcut]
  defstruct [:id, :shortcut, priority: :control, repeat: nil]

  @type priority :: :control | :window
  @typedoc "`repeat: nil` is the key's default (see \"Held keys\")."
  @type t :: %__MODULE__{
          id: String.t(),
          shortcut: String.t(),
          priority: priority(),
          repeat: boolean() | nil
        }

  @max_commands 64
  @max_id_bytes 128
  @max_shortcut_bytes 64
  @modifiers ~w(primary ctrl alt shift)
  @named_keys ~w(up down left right home end pageup pagedown delete backspace space enter escape
                 f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12)
  @once_per_press_keys ~w(space enter escape)

  @doc """
  Builds and validates one application command. Options: `priority:` (`:control` or
  `:window`), `repeat:` (whether a held key runs it again; see "Held keys").
  """
  @spec new(String.t(), String.t(), keyword()) :: t()
  def new(id, shortcut, opts \\ []) when is_list(opts) do
    {priority, rest} = Keyword.pop(opts, :priority, :control)
    {repeat, rest} = Keyword.pop(rest, :repeat)

    if rest != [] do
      raise ArgumentError, "unknown command options: #{inspect(Keyword.keys(rest))}"
    end

    validate!(%__MODULE__{id: id, shortcut: shortcut, priority: priority, repeat: repeat})
  end

  @doc "Validates command count, IDs, shortcuts, and uniqueness."
  @spec validate_all!([t()]) :: [t()]
  def validate_all!(commands) when is_list(commands) and length(commands) <= @max_commands do
    commands = Enum.map(commands, &validate!/1)
    reject_duplicates!(commands, & &1.id, "command id")
    reject_duplicates!(commands, & &1.shortcut, "command shortcut")
    commands
  end

  def validate_all!(commands) when is_list(commands) do
    raise ArgumentError, "a window supports at most #{@max_commands} commands"
  end

  def validate_all!(commands) do
    raise ArgumentError, "window commands must be a list; got: #{inspect(commands)}"
  end

  @doc """
  Whether holding the command's key down runs it again for each of the key's repeats:
  its `repeat:`, or the key's default (see "Held keys").
  """
  @spec repeat?(t()) :: boolean()
  def repeat?(%__MODULE__{repeat: repeat}) when is_boolean(repeat), do: repeat

  def repeat?(%__MODULE__{shortcut: shortcut}) do
    key = shortcut |> String.split("-") |> List.last()
    key not in @once_per_press_keys
  end

  @doc """
  Converts a command into its renderer-independent protocol tuple:
  `{id, shortcut, window_priority?, repeat?}`.
  """
  @spec to_payload(t()) :: {String.t(), String.t(), boolean(), boolean()}
  def to_payload(%__MODULE__{} = command),
    do: {command.id, command.shortcut, command.priority == :window, repeat?(command)}

  defp validate!(
         %__MODULE__{id: id, shortcut: shortcut, priority: priority, repeat: repeat} = command
       ) do
    validate_id!(id)
    validate_shortcut!(shortcut)

    unless priority in [:control, :window] do
      raise ArgumentError,
            "command priority must be :control or :window; got: #{inspect(priority)}"
    end

    unless repeat in [nil, true, false] do
      raise ArgumentError, "command repeat must be true or false; got: #{inspect(repeat)}"
    end

    command
  end

  defp validate!(command) do
    raise ArgumentError, "window commands must be GPUI.Command values; got: #{inspect(command)}"
  end

  defp validate_id!(id)
       when is_binary(id) and id != "" and byte_size(id) <= @max_id_bytes,
       do: :ok

  defp validate_id!(id) do
    raise ArgumentError,
          "command id must be a non-empty string of at most #{@max_id_bytes} bytes; got: #{inspect(id)}"
  end

  defp validate_shortcut!(shortcut)
       when is_binary(shortcut) and shortcut != "" and byte_size(shortcut) <= @max_shortcut_bytes do
    parts = String.split(shortcut, "-")
    modifiers = Enum.drop(parts, -1)
    key = List.last(parts)

    unless valid_modifiers?(modifiers) and valid_key?(key) do
      raise ArgumentError,
            "command shortcut must contain ordered primary, ctrl, alt, or shift modifiers " <>
              "plus one lowercase key or named key; got: #{inspect(shortcut)}"
    end
  end

  defp validate_shortcut!(shortcut) do
    raise ArgumentError,
          "command shortcut must be a non-empty string of at most #{@max_shortcut_bytes} bytes; " <>
            "got: #{inspect(shortcut)}"
  end

  defp valid_modifiers?(modifiers) do
    Enum.all?(modifiers, &(&1 in @modifiers)) and
      modifiers == Enum.filter(@modifiers, &(&1 in modifiers)) and
      length(modifiers) == MapSet.size(MapSet.new(modifiers))
  end

  defp valid_key?(key),
    do: is_binary(key) and (key in @named_keys or Regex.match?(~r/^[a-z0-9]$/, key))

  defp reject_duplicates!(commands, key, description) do
    values = Enum.map(commands, key)

    if length(values) != MapSet.size(MapSet.new(values)) do
      raise ArgumentError, "window #{description}s must be unique"
    end
  end
end
