defmodule GPUI.Application do
  @moduledoc """
  Behaviour and DSL for OTP-supervised GPUI applications.

  `mount/1` declares a session's initial windows. Interactive state belongs to
  each root view's assigns rather than an unused application-level state value.
  Window blocks may bind stable command IDs with `shortcut/2`; native and remote
  displays dispatch them to the same view handlers used by buttons and menus.
  """

  alias GPUI.WindowSpec

  @doc "Builds the initial renderer-independent window set for a session."
  @callback mount(term()) :: {:ok, [WindowSpec.t()]}
  @callback identity() :: GPUI.Application.Identity.t()

  @optional_callbacks identity: 0

  defmacro __using__(_opts) do
    quote do
      @behaviour GPUI.Application

      import GPUI.Application,
        only: [
          window: 2,
          window: 3,
          size: 2,
          min_size: 2,
          resizable: 1,
          chrome: 1,
          root: 1,
          root: 2,
          shortcut: 2,
          shortcut: 3,
          release_focus: 1
        ]

      def child_spec(opts) do
        %{
          id: Keyword.get(opts, :id, Keyword.get(opts, :name, __MODULE__)),
          start: {GPUI.Runtime, :start_link, [Keyword.put(opts, :app, __MODULE__)]}
        }
      end

      defoverridable child_spec: 1
    end
  end

  @doc "Returns and validates an application's declared identity, when present."
  @spec identity(module()) :: GPUI.Application.Identity.t() | nil
  def identity(app) when is_atom(app) do
    if function_exported?(app, :identity, 0) do
      app.identity() |> GPUI.Application.Identity.validate!()
    end
  end

  @doc false
  # The modules of the OTP application `otp_app` that use `GPUI.Application`, or
  # `:not_compiled` when it can't be loaded. `mix gpui.doctor` and `mix gpui.icon` find a
  # project's application with it.
  @spec modules(atom()) :: {:ok, [module()]} | :not_compiled
  def modules(otp_app) when is_atom(otp_app) do
    loaded = Application.load(otp_app)

    if loaded == :ok or loaded == {:error, {:already_loaded, otp_app}} do
      {:ok, Enum.filter(Application.spec(otp_app, :modules), &application?/1)}
    else
      :not_compiled
    end
  end

  defp application?(module) do
    Code.ensure_loaded?(module) and
      __MODULE__ in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))
  end

  @doc "Builds a keyed window specification from a DSL block."
  defmacro window(key, title, do: block) do
    window_ast(key, title, block)
  end

  @doc "Builds a window specification from a DSL block."
  defmacro window(title, do: block) do
    window_ast(nil, title, block)
  end

  defp window_ast(key, title, block) do
    entries = block_entries(block)

    quote do
      Enum.reduce(unquote(entries), %GPUI.WindowSpec{key: unquote(key), title: unquote(title)}, fn
        {:size, width, height}, spec ->
          %{spec | size: {width, height}}

        {:min_size, width, height}, spec ->
          %{spec | min_size: {width, height}}

        {:resizable, resizable}, spec ->
          %{spec | resizable: resizable}

        {:chrome, chrome}, spec ->
          %{spec | chrome: chrome}

        {:root, module, assigns}, spec ->
          %{spec | root: {module, Map.new(assigns)}}

        {:release_focus, release_focus}, spec ->
          %{spec | release_focus: release_focus}

        {:command, id, shortcut, opts}, spec ->
          %{spec | commands: spec.commands ++ [GPUI.Command.new(id, shortcut, opts)]}
      end)
    end
  end

  @doc "Declares a window size inside `window`."
  defmacro size(width, height), do: quote(do: {:size, unquote(width), unquote(height)})

  @doc "Declares a minimum window size inside `window`."
  defmacro min_size(width, height), do: quote(do: {:min_size, unquote(width), unquote(height)})

  @doc "Declares whether the native window can be resized by the user."
  defmacro resizable(value), do: quote(do: {:resizable, unquote(value)})

  @doc "Declares whether the window uses system or application-rendered content chrome."
  defmacro chrome(value), do: quote(do: {:chrome, unquote(value)})

  @doc """
  Binds an application command to a keyboard shortcut inside `window`. `priority: :window`
  makes it win over a focused button, link or radio; `repeat:` says whether the key held
  down runs it again (by default Space, Enter and Escape run once per press, other keys
  repeat). See `GPUI.Command`.
  """
  defmacro shortcut(id, keys, opts \\ []),
    do: quote(do: {:command, unquote(id), unquote(keys), unquote(opts)})

  @doc """
  Declares inside `window` whether Esc (when nothing in the window handles it) and a
  click where nothing takes the focus let go of the keyboard focus, so the window's
  plain-key shortcuts (Space, Enter) work again. On unless declared `false`.
  """
  defmacro release_focus(value), do: quote(do: {:release_focus, unquote(value)})

  @doc "Declares a root view inside `window`."
  defmacro root(module, assigns \\ []) do
    quote do
      {:root, unquote(module), unquote(assigns)}
    end
  end

  defp block_entries({:__block__, _meta, expressions}), do: expressions
  defp block_entries(expression), do: [expression]
end
