defmodule GPUI.Application.Identity do
  @moduledoc """
  Stable process-wide identity for a GPUI application.

  The identifier should use reverse-DNS form. `icon` is the application's icon
  (`GPUI.Application.Icon`), which GPUI applies to the native windows at runtime. Leave
  it `nil` to use the conventional `priv/branding/icon.png` (and optional
  `priv/branding/icon-small.png` for sizes of 32 px and below) when the application has
  one (`mix gpui.icon` installs them). Packaged builds still need the platform's own
  resources (macOS bundles, Windows executable resources, Linux desktop entries) from
  their release tooling; `mix gpui.icon --platforms` makes the icons they carry, the
  Linux ones named after `id`.
  """

  @enforce_keys [:id, :name]
  defstruct [:id, :name, :icon]

  @type t :: %__MODULE__{id: String.t(), name: String.t(), icon: GPUI.Application.Icon.t() | nil}

  @spec new!(keyword() | map()) :: t()
  def new!(attrs) do
    identity = struct!(__MODULE__, attrs)
    validate!(identity)
  end

  @spec validate!(t()) :: t()
  def validate!(%__MODULE__{id: id, name: name, icon: icon} = identity) do
    unless is_binary(id) and byte_size(id) in 3..255 and
             Regex.match?(~r/^[A-Za-z0-9]+(?:[.-][A-Za-z0-9_-]+)+$/, id) do
      raise ArgumentError, "application identity id must be a bounded reverse-DNS identifier"
    end

    unless is_binary(name) and String.trim(name) != "" and byte_size(name) <= 255 do
      raise ArgumentError, "application identity name must be non-empty UTF-8 text"
    end

    unless is_nil(icon) or match?(%GPUI.Application.Icon{}, icon) do
      raise ArgumentError,
            "application identity icon must be a GPUI.Application.Icon value or nil"
    end

    if icon, do: GPUI.Application.Icon.validate!(icon)

    identity
  end
end
