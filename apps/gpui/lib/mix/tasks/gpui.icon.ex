defmodule Mix.Tasks.Gpui.Icon do
  @shortdoc "Installs or checks the application icon (priv/branding/icon.png)"
  @moduledoc """
  Installs the application's master icon at `priv/branding/icon.png` (and optional small
  icon at `priv/branding/icon-small.png`), where GPUI finds them at runtime
  (`GPUI.Application.Icon`), and makes the platform icons packaged builds need from
  them. Modelled on mob's `mix mob.icon`: one master image (mob's `icon_source.png`)
  from which every size a platform needs is made, plus an optional small icon used for
  sizes of 32 px and below.

  Must be run from the project root (the directory containing `mix.exs`).

      mix gpui.icon --source PATH               # check an image and install it
      mix gpui.icon --small-source PATH         # check and install the small icon
      mix gpui.icon                             # check the installed icon(s)
      mix gpui.icon --source PATH --platforms   # also write the packaging icons
      mix gpui.icon --platforms --out DIR --name com.example.my-app

  Each image is decoded by GPUI's native library (`gpui_native`) exactly as the running
  app decodes its icon, so an image this task accepts is one the app can show, and a
  damaged one never replaces a working icon. The master must be a square PNG at least
  256×256 pixels; 1024×1024 is recommended, and a smaller one is installed with a
  warning. The optional small icon (`priv/branding/icon-small.png`) must be a square PNG
  at least 32×32 pixels; when present, every icon size of 32 px and below is scaled from
  it, both at runtime and when packaging. GPUI scales them at runtime to each window
  icon size, so the app itself needs no resized copies.

  ## Packaging icons

  With `--platforms` (as mob's `--adaptive` adds Android's adaptive icons) the installed
  master (and small icon when present) is also made into the icons a packaged build
  carries, in `priv/branding/generated/` or the `--out` directory:

    - `icon.ico` — Windows: 16, 24, 32, 48, 64 and 256 px (32-bit bitmaps below 256, a
      PNG at 256; 16, 24 and 32 from the small icon when present), for the executable's
      icon resource (`rcedit --set-icon`).
    - `icon.icns` — macOS: PNG entries `icp4`, `icp5`, `icp6`, `ic07`–`ic10` (16–1024 px)
      and their Retina variants `ic11`–`ic14` (`icp4`, `icp5` and `ic11` from the small
      icon when present; `icp6` and `ic12` are 64 px and come from the master), for the
      bundle's `Contents/Resources` (`CFBundleIconFile`).
    - `hicolor/<N>x<N>/apps/<id>.png` — Linux: 16, 32, 48, 64, 128, 256 and 512 px (16
      and 32 from the small icon when present), to install under `share/icons/hicolor/`.

  `<id>` is the application's identity id (`GPUI.Application.Identity`), which the
  desktop entry and the Wayland app id use too; `--name` sets it when the project has no
  single identity (at most 251 characters, so `<id>.png` fits a file name). They are
  made natively, scaled as the running app scales them, and only once the images and the
  name have been accepted: a refused image or name writes nothing. Files are overwritten,
  never removed: after the name changes, delete the old `hicolor/*/apps/<old id>.png`
  yourself.
  """

  use Mix.Task

  @switches [
    source: :string,
    small_source: :string,
    platforms: :boolean,
    out: :string,
    name: :string
  ]
  @target "priv/branding/icon.png"
  @small_target "priv/branding/icon-small.png"
  @generated "priv/branding/generated"
  @minimum 256
  @recommended 1024
  @small_minimum 32

  @impl Mix.Task
  def run(argv) do
    {opts, _args, _invalid} = OptionParser.parse(argv, strict: @switches)

    unless File.exists?("mix.exs") do
      Mix.raise("No mix.exs found. Run mix gpui.icon from your project root.")
    end

    if (opts[:out] || opts[:name]) && !opts[:platforms] do
      Mix.raise("--out and --name are for the packaging icons: add --platforms")
    end

    # The native library that decodes the image is one of the project's dependencies.
    Mix.Task.run("compile")

    # Known before anything is written, so a project without one changes nothing.
    platforms? = Keyword.get(opts, :platforms, false)
    name = if platforms?, do: package_name!(opts[:name])
    source = opts[:source]
    small_source = opts[:small_source]

    need_master? = platforms? or (is_nil(source) and is_nil(small_source))
    check_existing_small? = platforms? or is_nil(source)

    master_plan = plan_master(source, need_master?)
    small_plan = plan_small(small_source, check_existing_small?)

    apply_plan(master_plan, "Icon")
    apply_plan(small_plan, "Small icon")

    if name do
      small_path = if File.exists?(@small_target), do: Path.expand(@small_target)
      package!(Keyword.get(opts, :out, @generated), name, small_path)
    end
  end

  defp plan_master(nil, false), do: :skip

  defp plan_master(nil, true) do
    unless File.exists?(@target) do
      Mix.raise("No icon at #{@target}. Install one with: mix gpui.icon --source PATH")
    end

    Mix.shell().info("Checking icon #{@target}...")
    {width, height} = check!(@target, &check/1)
    {:checked, @target, {width, height}}
  end

  defp plan_master(source, _need_master?) do
    unless File.exists?(source) do
      Mix.raise("Source file not found: #{source}")
    end

    Mix.shell().info("Installing icon from #{source}...")
    {width, height} = check!(source, &check/1)
    {:install, source, @target, {width, height}, File.read!(source)}
  end

  defp plan_small(nil, false), do: :skip

  defp plan_small(nil, true) do
    if File.exists?(@small_target) do
      Mix.shell().info("Checking small icon #{@small_target}...")
      {width, height} = check!(@small_target, &check_small/1)
      {:checked, @small_target, {width, height}}
    else
      :skip
    end
  end

  defp plan_small(source, _check_existing?) do
    unless File.exists?(source) do
      Mix.raise("Source file not found: #{source}")
    end

    Mix.shell().info("Installing small icon from #{source}...")
    {width, height} = check!(source, &check_small/1)
    {:install, source, @small_target, {width, height}, File.read!(source)}
  end

  defp apply_plan(:skip, _label), do: :ok

  defp apply_plan({:checked, target, {width, height}}, label) do
    Mix.shell().info("#{label} OK: #{target} (#{width}×#{height})")
  end

  defp apply_plan({:install, source, target, {width, height}, bytes}, label) do
    File.mkdir_p!(Path.dirname(target))

    unless Path.expand(source) == Path.expand(target) do
      File.write!(target, bytes)
    end

    Mix.shell().info("#{label} written to #{target} (#{width}×#{height})")
  end

  defp check!(path, checker) do
    case checker.(path) do
      {:ok, size, nil} ->
        size

      {:ok, size, warning} ->
        Mix.shell().info("#{IO.ANSI.yellow()}Warning: #{warning}#{IO.ANSI.reset()}")
        size

      {:error, :native_backend_unavailable} ->
        Mix.raise(
          "mix gpui.icon decodes the image with GPUI's native library, which isn't " <>
            "available. Add gpui_native to the project's dependencies and compile it."
        )

      {:error, message} ->
        Mix.raise(message)
    end
  end

  @doc false
  # The image at `path` as the running app would decode it: its size and `nil`, or a
  # warning when it's usable but too small to stay sharp; or why it can't be the icon.
  # `mix gpui.doctor` reports the installed icon with it.
  @spec check(Path.t()) ::
          {:ok, {pos_integer(), pos_integer()}, String.t() | nil}
          | {:error, :native_backend_unavailable | String.t()}
  def check(path), do: check_image(path, @minimum, @recommended, "an icon")

  @doc false
  # The small icon image at `path` as the running app would decode it: its size and
  # `nil`, or why it can't be the small icon (a square PNG, at least 32×32).
  # `mix gpui.doctor` reports the installed small icon with it.
  @spec check_small(Path.t()) ::
          {:ok, {pos_integer(), pos_integer()}, String.t() | nil}
          | {:error, :native_backend_unavailable | String.t()}
  def check_small(path), do: check_image(path, @small_minimum, nil, "a small icon")

  defp check_image(path, minimum, recommended, label) do
    case GPUI.Native.Backend.check_app_icon(Path.expand(path)) do
      {:ok, {width, height}} -> check_size(path, width, height, minimum, recommended, label)
      {:error, :native_backend_unavailable} -> {:error, :native_backend_unavailable}
      {:error, reason} -> {:error, "#{path} isn't a PNG GPUI can show: #{reason}"}
    end
  end

  defp check_size(path, width, height, minimum, recommended, label) do
    cond do
      width != height ->
        {:error, "#{path} must be square; it is #{width}×#{height}"}

      width < minimum ->
        {:error, "#{path} is #{width}×#{height}; #{label} must be at least #{minimum}×#{minimum}"}

      is_integer(recommended) and width < recommended ->
        {:ok, {width, height},
         "#{path} is #{width}×#{height}; #{recommended}×#{recommended} is recommended so large icons stay sharp."}

      true ->
        {:ok, {width, height}, nil}
    end
  end

  # The packaging icons' Linux name: `--name`, or the id of the project's application
  # identity. Either way `<name>.png` must be a file name every platform can write.
  defp package_name!(nil) do
    case identity_ids() do
      [id] ->
        icon_name!(id, "the identity id #{id}")

      [] ->
        Mix.raise(
          "--platforms names the Linux icons after the application's identity id, and " <>
            "this project has no GPUI.Application with an identity/0. Pass --name ID " <>
            "(e.g. --name com.example.my-app)."
        )

      ids ->
        ids = Enum.join(ids, ", ")

        Mix.raise(
          "This project's applications have several identity ids (#{ids}); " <>
            "choose the icons' with --name ID."
        )
    end
  end

  defp package_name!(name), do: icon_name!(name, "--name #{name}")

  # File systems (NTFS, ext4, APFS) allow 255 bytes for a file name: the name and ".png".
  @max_icon_name 255 - byte_size(".png")

  defp icon_name!(name, origin) do
    cond do
      not Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/, name) ->
        Mix.raise(
          "#{origin} isn't an icon name: use letters, digits, '.', '_' and '-', " <>
            "like an identity id (com.example.my-app)"
        )

      byte_size(name) > @max_icon_name ->
        Mix.raise(
          "#{origin} is too long for an icon name: <name>.png must fit a 255-byte file " <>
            "name, so at most #{@max_icon_name} characters. Pass a shorter --name ID."
        )

      true ->
        name
    end
  end

  # The identity ids of the project's `GPUI.Application` modules (none in an umbrella's
  # root).
  defp identity_ids do
    with app when not is_nil(app) <- Mix.Project.config()[:app],
         {:ok, modules} <- GPUI.Application.modules(app) do
      modules
      |> Enum.flat_map(&identity_id/1)
      |> Enum.uniq()
    else
      _none -> []
    end
  end

  defp identity_id(module) do
    case GPUI.Application.identity(module) do
      nil -> []
      identity -> [identity.id]
    end
  end

  # Makes every packaging icon from the installed master (and optional small icon)
  # before writing any.
  defp package!(out, name, small_path) do
    icons =
      case GPUI.Native.Backend.package_app_icon(Path.expand(@target), small_path) do
        {:ok, icons} ->
          icons

        {:error, reason} ->
          Mix.raise("Couldn't make the packaging icons from #{@target}: #{reason}")
      end

    ico = Path.join(out, "icon.ico")
    icns = Path.join(out, "icon.icns")
    hicolor = Path.join([out, "hicolor", "<N>x<N>", "apps", "#{name}.png"])

    files =
      [{ico, icons.ico}, {icns, icons.icns}] ++
        for {size, png} <- icons.hicolor do
          {Path.join([out, "hicolor", "#{size}x#{size}", "apps", "#{name}.png"]), png}
        end

    for {path, bytes} <- files do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end

    icns_sizes = icons.icns_entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()

    Mix.shell().info("Packaging icons written to #{out}")
    Mix.shell().info("  Windows: #{ico} (#{sizes(icons.ico_sizes)})")
    Mix.shell().info("  macOS:   #{icns} (#{sizes(icns_sizes)})")
    Mix.shell().info("  Linux:   #{hicolor} (#{sizes(Enum.map(icons.hicolor, &elem(&1, 0)))})")

    if small_path do
      Mix.shell().info("  Small:   #{@small_target} (sizes ≤ 32 px)")
    end
  end

  defp sizes(sizes), do: "#{Enum.join(sizes, ", ")} px"
end
