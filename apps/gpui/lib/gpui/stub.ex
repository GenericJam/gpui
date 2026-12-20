defmodule GPUI.Stub do
  @moduledoc """
  Named dependency fakes for driving a running GPUI application in agent tests, smoke
  flows and ExUnit tests without hitting external services, hardware or the network.

  An application marks the boundaries where an outside dependency enters with two seams:

    * `call/4` — wraps a call to the dependency. When `config :gpui, stubs: false` (the
      default when `Mix.env() == :prod`), the macro expands directly to `real_fun.()` so
      production builds carry no stubbing code. Otherwise it does one ETS lookup and
      passes through unless a fake for that name is active.
    * `sink/2` — registers the process that receives asynchronous events from that
      dependency, so an active fake's `emit` sends the real message shapes straight to
      it.

  ## Defining a fake

  Keep fake modules out of production builds (e.g. under `dev/support` or behind
  `if Mix.env() != :prod`):

      defmodule MyApp.Stubs.PhoneLink do
        use GPUI.Stub,
          name: :phone_link,
          doc: "Pretend phones; no TLS, no mDNS",
          scenarios: ["none"]

        @impl GPUI.Stub
        def init("none"), do: {:ok, %{phones: []}}
        def init(%{"phones" => names}), do: {:ok, %{phones: names}}

        @impl GPUI.Stub
        def handle_call(:open_pairing, _args, state),
          do: {:reply, {:ok, %{qr: "stub-qr", code: "123456"}}, state}

        @impl GPUI.Stub
        def handle_emit("page_received", %{"phone" => phone}, state),
          do: {:emit, [{:phone_event, self(), {:page_received, phone}}], state}
      end

  ## Supervision

  Add `{GPUI.Stub, fakes: [MyApp.Stubs.PhoneLink]}` (or `{GPUI.Stub, fakes: stub_fakes()}`
  returning `[]` when fake modules are compiled out) to the application's supervision
  tree ahead of the processes that call the seams. `GPUI.Stub` is harmless in `:prod`
  and may stay in the supervision tree in every environment:

    * When `config :gpui, stubs: false` (the default in `:prod`), `call/4` compiles
      directly to `real_fun.()`.
    * When inspection is off (`GPUI_INSPECT=1` and `config :gpui, inspect: true` are
      both unset), `start_link/1` returns `:ignore` and seams pass straight through.
    * When inspection is on with no fake modules registered, `GPUI.Stub` starts inert
      regardless of `GPUI_STUBS` and never fails supervisor startup.
    * Unknown or unregistered names in `GPUI_STUBS` log one warning naming them and are
      ignored; explicit runtime requests (`enable/2`, the inspector `stub` command)
      remain strict and report an error.

  To enable fakes from boot (for dependencies that start during `init/1`), set
  `GPUI_STUBS` to a JSON object mapping stub names to their `with` value, e.g.
  `GPUI_STUBS='{"phone_link":"none"}'`.
  """

  alias GPUI.Stub.Registry

  @typedoc "Registered stub name (atom in Elixir; matched by string name from JSON)."
  @type name :: atom() | String.t()

  @typedoc "One recorded call to a stubbed seam."
  @type call_entry :: %{
          fun: atom(),
          args: list(),
          result: term(),
          at_ms: integer()
        }

  @typedoc "A stub's public status as reported by `list/1` and the inspector `stubs` command."
  @type info :: %{
          name: atom(),
          doc: String.t(),
          scenarios: [String.t() | map()],
          active: boolean(),
          with: term(),
          calls: [call_entry()]
        }

  defmodule ReentryError do
    @moduledoc "Raised when a fake callback re-enters a `GPUI.Stub.call/4` seam."
    defexception [:caller_stub, :seam, :fun, :arity]

    @impl Exception
    def message(%{caller_stub: caller, seam: seam, fun: fun, arity: arity}) do
      "stub #{inspect(caller)} cannot re-enter seam #{inspect(seam)}.#{fun}/#{arity} " <>
        "while handling a stub callback"
    end
  end

  defmodule CancelledError do
    @moduledoc """
    Raised when an active fake is reset or stopped while a seam call to it is in flight,
    rather than falling through to the real dependency.
    """
    defexception [:seam, :fun, :arity]

    @impl Exception
    def message(%{seam: seam, fun: fun, arity: arity}) do
      "stub #{inspect(seam)} was reset or stopped while #{fun}/#{arity} was in flight"
    end
  end

  @doc """
  Initializes the fake with the `with` value (a scenario string, JSON map or Elixir term).
  Return `{:ok, state}` or `{:error, reason}`.
  """
  @callback init(term()) :: {:ok, term()} | {:error, term()}

  @doc """
  Handles a call to `fun` with `args` at the seam. Return `{:reply, value, new_state}` to
  answer and record the call, or `:passthrough` to execute the real function instead.
  """
  @callback handle_call(atom(), list(), term()) :: {:reply, term(), term()} | :passthrough

  @doc """
  Builds messages to send to the stub's registered sink (`sink/2`). Return
  `{:emit, messages, new_state}` or `{:error, reason}`.
  """
  @callback handle_emit(String.t(), map(), term()) ::
              {:emit, [term()], term()} | {:error, term()}

  @doc "Optional list of scenario names or descriptions advertised by `stubs`."
  @callback scenarios() :: [String.t() | map()]

  @doc "Optional cleanup callback invoked when an active fake stops or is reset."
  @callback terminate(term()) :: term()

  @optional_callbacks scenarios: 0, terminate: 1

  defmacro __using__(opts) do
    name = Keyword.fetch!(opts, :name)
    doc = Keyword.get(opts, :doc, "")
    scenarios = Keyword.get(opts, :scenarios, [])

    unless is_atom(name) and name != nil do
      raise ArgumentError, "use GPUI.Stub expects :name to be an atom, got: #{inspect(name)}"
    end

    quote do
      @behaviour GPUI.Stub

      @doc false
      @spec __stub__(:name | :doc | :scenarios) :: term()
      def __stub__(:name), do: unquote(name)
      def __stub__(:doc), do: unquote(doc)
      def __stub__(:scenarios), do: scenarios()

      @impl GPUI.Stub
      def init(value), do: {:ok, value}

      @impl GPUI.Stub
      def handle_call(_fun, _args, _state), do: :passthrough

      @impl GPUI.Stub
      def handle_emit(event, _args, _state),
        do: {:error, "stub #{inspect(unquote(name))} does not handle emit #{inspect(event)}"}

      @impl GPUI.Stub
      def scenarios, do: unquote(scenarios)

      @impl GPUI.Stub
      def terminate(_state), do: :ok

      defoverridable init: 1, handle_call: 3, handle_emit: 3, scenarios: 0, terminate: 1
    end
  end

  @doc """
  Marks a call seam for stub `name`.

  When `config :gpui, stubs: false` (default when `Mix.env() == :prod`, read via
  `Application.compile_env/4` as the caller compiles), expands directly to `real_fun.()`.
  Otherwise dispatches to the active fake for `name`, or calls `real_fun.()` when the
  registry is not running, `name` is unregistered/inactive, or the fake returns
  `:passthrough`.
  """
  defmacro call(name, fun, args, real_fun) do
    if __stubs_enabled__(__CALLER__) do
      quote do
        GPUI.Stub.__call__(unquote(name), unquote(fun), unquote(args), unquote(real_fun))
      end
    else
      quote do
        unquote(real_fun).()
      end
    end
  end

  @doc false
  @spec __stubs_enabled__(Macro.Env.t()) :: boolean()
  def __stubs_enabled__(caller) do
    default =
      if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0),
        do: Mix.env() != :prod,
        else: false

    if caller.module do
      Application.compile_env(caller, :gpui, :stubs, default)
    else
      Application.get_env(:gpui, :stubs, default)
    end
  end

  @doc false
  @spec __active__?(atom()) :: boolean()
  def __active__?(name) when is_atom(name) do
    case :ets.whereis(Registry.table()) do
      :undefined ->
        false

      tid ->
        check_reentry!(name, :__active__?, [])
        lookup_active(tid, name) != nil
    end
  end

  @doc false
  @spec __call__(atom(), atom(), list(), (-> result)) :: result when result: term()
  def __call__(name, fun, args, real_fun)
      when is_atom(name) and is_atom(fun) and is_list(args) and is_function(real_fun, 0) do
    case :ets.whereis(Registry.table()) do
      :undefined ->
        real_fun.()

      tid ->
        check_reentry!(name, fun, args)
        dispatch(tid, name, fun, args, real_fun)
    end
  end

  defp check_reentry!(name, fun, args) do
    if caller = Process.get(:"$gpui_stub_in_fake") do
      raise ReentryError, caller_stub: caller, seam: name, fun: fun, arity: length(args)
    end
  end

  defp dispatch(tid, name, fun, args, real_fun) do
    case lookup_active(tid, name) do
      nil ->
        real_fun.()

      {worker, gen} ->
        invoke_worker(worker, gen, name, fun, args, real_fun)
    end
  end

  defp lookup_active(tid, name) do
    case :ets.lookup(tid, {:active, name}) do
      [{{:active, ^name}, worker, _module, _with, gen}] -> {worker, gen}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp invoke_worker(worker, gen, name, fun, args, real_fun) do
    case GPUI.Stub.Worker.call(worker, fun, args) do
      {:reply, value} ->
        Registry.record_call(name, gen, fun, args, value)
        value

      :passthrough ->
        real_fun.()

      {:raise, exception, stacktrace} ->
        reraise exception, stacktrace

      {:error, message} ->
        raise RuntimeError, message

      :stopped ->
        raise CancelledError, seam: name, fun: fun, arity: length(args)
    end
  end

  @doc """
  Child specification for `{GPUI.Stub, fakes: [...]}` in an application's supervision
  tree. Starts only when inspection is on (`GPUI_INSPECT=1` or
  `config :gpui, inspect: true`), or when `enabled: true` is passed explicitly.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    Supervisor.child_spec(
      %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}},
      type: :supervisor
    )
  end

  @doc """
  Starts the stub supervisor (`GPUI.Stub.Support`, `GPUI.Stub.Workers`, and
  `GPUI.Stub.Registry`), or returns `:ignore` when inspection is off and `enabled: true`
  is not set.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    if enabled?(opts) do
      children = [
        {DynamicSupervisor, name: GPUI.Stub.Support, strategy: :one_for_one},
        {DynamicSupervisor, name: GPUI.Stub.Workers, strategy: :one_for_one},
        {Registry, opts}
      ]

      Supervisor.start_link(children, strategy: :rest_for_one, name: GPUI.Stub.Supervisor)
    else
      :ignore
    end
  end

  @doc "Whether stubs would start for `opts`."
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) do
    Keyword.get(opts, :enabled, false) == true or GPUI.Inspector.Server.enabled?()
  end

  @doc "Whether the stub registry is running."
  @spec running?() :: boolean()
  def running?, do: :ets.whereis(Registry.table()) != :undefined

  @doc """
  Registers `pid` as the event sink for stub `name` (what `emit/3` sends messages to).
  A no-op when the stub registry is not running.
  """
  @spec sink(atom(), pid()) :: :ok
  def sink(name, pid) when is_atom(name) and is_pid(pid) do
    if running?(), do: Registry.sink(name, pid), else: :ok
  end

  @doc "Registers fake module `module` (`use GPUI.Stub`) in a running registry."
  @spec register(module()) :: :ok
  def register(module) when is_atom(module), do: Registry.register(module)

  @doc "Unregisters fake `name`, stopping any active worker for it."
  @spec unregister(name()) :: :ok
  def unregister(name), do: Registry.unregister(name)

  @doc "Activates registered stub `name` with `with_value`."
  @spec enable(name(), term()) :: map()
  def enable(name, with_value), do: Registry.enable(name, with_value)

  @doc "Asks active stub `name` to emit `event` with `args` into its registered sink."
  @spec emit(name(), String.t(), map()) :: map()
  def emit(name, event, args \\ %{}) when is_binary(event) and is_map(args),
    do: Registry.emit(name, event, args)

  @doc "Resets registered stub `name` (turns it off and clears its call log)."
  @spec reset(name()) :: map()
  def reset(name), do: Registry.reset(name)

  @doc "Resets every registered stub (no-op when the registry is not running)."
  @spec reset_all() :: map()
  def reset_all do
    if running?(), do: Registry.reset_all(), else: %{reset: true, stubs: []}
  end

  @doc """
  Lists registered stubs and their call logs. Options: `name:` to read one stub,
  `clear: true` to clear the returned stubs' call logs.
  """
  @spec list(keyword()) :: [info()]
  def list(opts \\ []) do
    if running?(), do: Registry.list(opts), else: []
  end

  @doc "Returns recorded calls for `name` (or `[]` when the registry is not running)."
  @spec calls(name(), keyword()) :: [call_entry()]
  def calls(name, opts \\ []) do
    if running?(), do: Registry.calls(name, opts), else: []
  end

  @doc false
  @spec record_call(atom(), pos_integer() | pid() | :any, atom(), list(), term()) :: :ok
  def record_call(name, token \\ :any, fun, args, result) when is_atom(name) and is_atom(fun) do
    if running?(), do: Registry.record_call(name, token, fun, args, result), else: :ok
  end

  @doc false
  @spec call_mark() :: non_neg_integer() | nil
  def call_mark do
    if running?(), do: Registry.call_mark(), else: nil
  end

  @doc false
  @spec calls_since(non_neg_integer() | nil, non_neg_integer() | :infinity | nil) :: [map()]
  def calls_since(from_mark, to_mark \\ :infinity)
  def calls_since(nil, _to_mark), do: []

  def calls_since(from_mark, to_mark) when is_integer(from_mark) do
    upper = if is_integer(to_mark), do: to_mark, else: :infinity
    if running?(), do: Registry.calls_since(from_mark, upper), else: []
  end

  @doc false
  @spec action_mark() :: non_neg_integer()
  def action_mark do
    if running?(), do: Registry.action_mark(), else: 0
  end

  @doc false
  @spec parse_command(map()) ::
          {:ok,
           :reset_all
           | {:reset, String.t()}
           | {:with, String.t(), term()}
           | {:emit, String.t(), String.t(), map()}}
          | {:error, String.t()}
  def parse_command(args) when is_map(args) do
    has_with? = Map.has_key?(args, "with")
    has_emit? = is_binary(args["emit"])
    reset? = args["reset"] == true
    name = args["name"]

    cond do
      reset? and is_nil(name) and not has_with? and not has_emit? ->
        {:ok, :reset_all}

      reset? and is_binary(name) and not has_with? and not has_emit? ->
        {:ok, {:reset, name}}

      has_with? and is_binary(name) and not has_emit? and not reset? ->
        {:ok, {:with, name, args["with"]}}

      has_emit? and is_binary(name) and not has_with? and not reset? ->
        {:ok, {:emit, name, args["emit"], args["args"] || %{}}}

      true ->
        {:error,
         "stub requires {name, with}, {name, emit, args?}, {name, reset: true}, or {reset: true}"}
    end
  end

  @doc false
  @spec actions_since(non_neg_integer()) :: {[map()], non_neg_integer()}
  def actions_since(mark) when is_integer(mark) do
    if running?(), do: Registry.actions_since(mark), else: {[], mark}
  end
end
