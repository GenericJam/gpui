defmodule GPUI.Application.Icon do
  @moduledoc """
  The application's icon, which GPUI puts on its native windows while it runs.

  An application keeps its branding assets in `priv/branding/`. Its icon is one master
  image there, `priv/branding/icon.png`: a square PNG, 1024×1024 recommended, like
  mob's `icon_source.png`. `mix gpui.icon --source PATH` checks an image and installs
  it there (as `mix mob.icon --source` does for mob). An identity without `icon` uses
  that file when it exists and nothing when it doesn't.

  Set `icon` to use another file: `source` is a path relative to the OTP application
  that owns the `GPUI.Application` module (`Application.app_dir/1`), so `priv/...`
  works in development builds and releases alike. It names a PNG, or a directory of
  PNGs that are the same artwork at several sizes (an asset set; each use takes the
  size that fits it best, read from the images).

  At runtime GPUI scales the artwork with a high-quality filter to what each platform
  asks for: on Windows every window's big and small icon at its DPI (taskbar, Alt+Tab,
  title bar), made again when the window moves to a monitor with another scale; on
  Linux the X11 window icon (Wayland reads the icon from the desktop entry matching the
  identity's id); on macOS the Dock icon. An icon that is missing, can't be read or
  can't be decoded is logged as a warning and the windows keep the icon they had.
  Headless windows keep the default.

  Packaged builds also need the icon in their platform's own form (an executable
  resource, an app bundle's `.icns`, a desktop entry's theme icons):
  `mix gpui.icon --platforms` makes those from the master icon.
  """

  @enforce_keys [:source]
  defstruct [:source, :description]

  @type t :: %__MODULE__{source: String.t(), description: String.t() | nil}

  @default_source "priv/branding/icon.png"

  @spec new!(keyword() | map()) :: t()
  def new!(attrs), do: attrs |> then(&struct!(__MODULE__, &1)) |> validate!()

  @spec validate!(t()) :: t()
  def validate!(%__MODULE__{source: source, description: description} = icon) do
    unless valid_source?(source) do
      raise ArgumentError,
            "application icon source must be a bounded relative path without traversal"
    end

    unless is_nil(description) or
             (is_binary(description) and String.valid?(description) and description != "" and
                byte_size(description) <= 512) do
      raise ArgumentError,
            "application icon description must be bounded non-empty UTF-8 text or nil"
    end

    icon
  end

  @doc "Where an application's icon is when its identity names none: `#{@default_source}`."
  @spec default_source() :: String.t()
  def default_source, do: @default_source

  @doc """
  The PNG files of `application`'s icon: `icon`'s source, or the conventional
  `#{@default_source}` when `icon` is `nil`.

  Paths are resolved against the application directory of the OTP application that
  owns the `application` module. Returns `:none` when `icon` is `nil` and there is no
  conventional icon, and an error when an explicit source isn't there, can't be read, or
  is a directory holding no PNG.
  """
  @spec files(t() | nil, module()) :: {:ok, [Path.t(), ...]} | :none | {:error, term()}
  def files(nil, application) when is_atom(application) do
    with {:ok, dir} <- app_dir(application),
         path = Path.join(dir, @default_source),
         true <- File.regular?(path) do
      {:ok, [path]}
    else
      _missing -> :none
    end
  end

  def files(%__MODULE__{source: source}, application) when is_atom(application) do
    with {:ok, dir} <- app_dir(application) do
      path = Path.join(dir, source)

      case File.stat(path) do
        {:ok, %File.Stat{type: :directory}} -> pngs_in(path)
        {:ok, %File.Stat{type: :regular}} -> {:ok, [path]}
        {:ok, %File.Stat{}} -> {:error, {:icon_not_found, path}}
        {:error, reason} when reason in [:enoent, :enotdir] -> {:error, {:icon_not_found, path}}
        {:error, reason} -> {:error, {:icon_unreadable, path, reason}}
      end
    end
  end

  defp app_dir(application) do
    case Application.get_application(application) do
      nil ->
        {:error, {:no_otp_application, application}}

      otp_app ->
        try do
          {:ok, Application.app_dir(otp_app)}
        rescue
          ArgumentError -> {:error, {:no_otp_application, application}}
        end
    end
  end

  defp pngs_in(dir) do
    with {:ok, names} <- list(dir) do
      names
      |> Enum.filter(&(String.downcase(Path.extname(&1)) == ".png"))
      |> Enum.sort()
      |> Enum.map(&Path.join(dir, &1))
      |> Enum.filter(&File.regular?/1)
      |> case do
        [] -> {:error, {:no_png_in_icon_directory, dir}}
        paths -> {:ok, paths}
      end
    end
  end

  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> {:ok, names}
      {:error, reason} -> {:error, {:icon_unreadable, dir, reason}}
    end
  end

  defp valid_source?(source)
       when is_binary(source) and source != "" and byte_size(source) <= 1_024 do
    String.valid?(source) and Path.type(source) == :relative and
      Enum.all?(Path.split(source), &(&1 not in ["..", "."]))
  end

  defp valid_source?(_source), do: false
end
