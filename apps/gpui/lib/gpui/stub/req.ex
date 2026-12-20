if Code.ensure_loaded?(Req) and Code.ensure_loaded?(Req.Test) and
     Code.ensure_loaded?(Plug.Conn) do
  defmodule GPUI.Stub.Req.Owner do
    @moduledoc false
    # Supervised under `GPUI.Stub.Support`: owns `Req.Test` stubs while HTTP stubs are
    # active and releases `Req.Test` back to private mode as soon as no HTTP stubs remain
    # active or when the stub supervisor shuts down.

    use GenServer

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(_opts) do
      GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
    end

    @spec register(term(), pid(), (Plug.Conn.t() -> Plug.Conn.t())) :: :ok
    def register(key, worker, plug) when is_pid(worker) and is_function(plug, 1) do
      owner = ensure_started()
      GenServer.call(owner, {:register, key, worker, plug}, :infinity)
    end

    @spec unregister(term(), pid()) :: :ok
    def unregister(key, worker) when is_pid(worker) do
      case Process.whereis(__MODULE__) do
        pid when is_pid(pid) ->
          GenServer.call(pid, {:unregister, key, worker}, 5_000)

        nil ->
          :ok
      end
    catch
      :exit, _gone -> :ok
    end

    defp ensure_started do
      case Process.whereis(__MODULE__) do
        pid when is_pid(pid) ->
          pid

        nil ->
          spec =
            Supervisor.child_spec({__MODULE__, []},
              id: __MODULE__,
              restart: :temporary
            )

          case DynamicSupervisor.start_child(GPUI.Stub.Support, spec) do
            {:ok, pid} -> pid
            {:error, {:already_started, pid}} -> pid
          end
      end
    end

    @impl GenServer
    def init(:ok) do
      Process.flag(:trap_exit, true)
      {:ok, %{active: %{}, monitors: %{}, shared?: false}}
    end

    @impl GenServer
    def handle_call({:register, key, worker, plug}, _from, state) do
      state =
        if state.shared? do
          state
        else
          Req.Test.set_req_test_to_shared()
          %{state | shared?: true}
        end

      Req.Test.stub(key, plug)
      state = drop_existing(state, key)
      ref = Process.monitor(worker)

      state = %{
        state
        | active: Map.put(state.active, key, {worker, ref}),
          monitors: Map.put(state.monitors, ref, {key, worker})
      }

      {:reply, :ok, state}
    end

    def handle_call({:unregister, key, worker}, _from, state) do
      state = remove_worker(state, key, worker)
      {:reply, :ok, maybe_release_shared(state)}
    end

    @impl GenServer
    def handle_info({:DOWN, ref, :process, worker, _reason}, state) do
      case Map.pop(state.monitors, ref) do
        {nil, monitors} ->
          {:noreply, %{state | monitors: monitors}}

        {{key, ^worker}, monitors} ->
          state = %{state | monitors: monitors}
          state = remove_matching(state, key, worker, ref)
          {:noreply, maybe_release_shared(state)}

        {_other, monitors} ->
          {:noreply, %{state | monitors: monitors}}
      end
    end

    @impl GenServer
    def terminate(_reason, state) do
      if state.shared? do
        try do
          Req.Test.set_req_test_to_private()
        catch
          :exit, _gone -> :ok
        end
      end

      :ok
    end

    defp drop_existing(state, key) do
      case Map.pop(state.active, key) do
        {nil, active} ->
          %{state | active: active}

        {{_worker, ref}, active} ->
          Process.demonitor(ref, [:flush])
          %{state | active: active, monitors: Map.delete(state.monitors, ref)}
      end
    end

    defp remove_worker(state, key, worker) do
      case Map.get(state.active, key) do
        {^worker, ref} ->
          Process.demonitor(ref, [:flush])

          %{
            state
            | active: Map.delete(state.active, key),
              monitors: Map.delete(state.monitors, ref)
          }

        _other ->
          state
      end
    end

    defp remove_matching(state, key, worker, ref) do
      case Map.get(state.active, key) do
        {^worker, ^ref} -> %{state | active: Map.delete(state.active, key)}
        _other -> state
      end
    end

    defp maybe_release_shared(%{shared?: true, active: active} = state)
         when map_size(active) == 0 do
      Req.Test.set_req_test_to_private()
      %{state | shared?: false}
    end

    defp maybe_release_shared(state), do: state
  end

  defmodule GPUI.Stub.Req do
    @moduledoc """
    Ready-made HTTP stub backed by `Req.Test`. Compiled only when `:req` (and `:plug`)
    are loaded.

    Register `GPUI.Stub.Req` in `{GPUI.Stub, fakes: [GPUI.Stub.Req]}` (name `:http`), or
    define a named one with `use GPUI.Stub.Req, name: :billing, doc: "..."`.

    In the application's HTTP client, attach the stub seam:

        require GPUI.Stub.Req

        Req.get!("https://api.example.com/items", GPUI.Stub.Req.options(:http))

        # or on a Req.Request pipeline:
        Req.new(url: "https://api.example.com/items")
        |> GPUI.Stub.Req.attach(:http)
        |> Req.request!()

    When `config :gpui, stubs: false` (default in `:prod`), `options/1` compiles to `[]`
    and `attach/2` compiles to `request`.

    ## `with` values

      * A response map applied to every request:
        `%{"status" => 200, "json" => %{"ok" => true}}`,
        `%{"status" => 200, "text" => "hello"}`,
        `%{"status" => 200, "html" => "<p>hi</p>"}`,
        `%{"headers" => %{"x-req" => "1"}, "body" => "..."}`,
        or `%{"error" => "timeout"}` (known transport errors: `"timeout"`,
        `"econnrefused"`, `"closed"`, `"nxdomain"`).
      * A route table:
        `%{"routes" => [%{"method" => "GET", "path" => "/items", "json" => ...}, ...]}`.
        First matching route wins; unmatched requests return 404.
      * A plug function `fn conn -> ... end` (in Elixir tests).

    Every request answered through the stub is recorded in `GPUI.Stub`'s call log under
    `:request` with `[method, path, query]` and `%{status: status}` (or `%{error: reason}`).
    """

    use GPUI.Stub,
      name: :http,
      doc: "Stub Req HTTP requests through Req.Test"

    alias GPUI.Stub.Req.Owner

    @transport_errors %{
      "timeout" => :timeout,
      "econnrefused" => :econnrefused,
      "closed" => :closed,
      "nxdomain" => :nxdomain
    }

    defmacro __using__(opts) do
      name = Keyword.fetch!(opts, :name)
      doc = Keyword.get(opts, :doc, "Stub Req HTTP requests through Req.Test")
      scenarios = Keyword.get(opts, :scenarios, [])

      quote do
        use GPUI.Stub, name: unquote(name), doc: unquote(doc), scenarios: unquote(scenarios)

        @impl GPUI.Stub
        def init(spec), do: GPUI.Stub.Req.init_for(unquote(name), spec)

        @impl GPUI.Stub
        def terminate(state), do: GPUI.Stub.Req.terminate(state)

        defoverridable init: 1, terminate: 1
      end
    end

    @doc """
    Returns `[plug: {Req.Test, key}]` when stub `name` is active, else `[]`. Compiles to
    `[]` when `config :gpui, stubs: false` (default in `:prod`).
    """
    defmacro options(name \\ :http) do
      if GPUI.Stub.__stubs_enabled__(__CALLER__) do
        quote do
          GPUI.Stub.Req.__options__(unquote(name))
        end
      else
        []
      end
    end

    @doc """
    Merges `options(name)` into `req` (`%Req.Request{}`) when stub `name` is active.
    Compiles to `req` when `config :gpui, stubs: false` (default in `:prod`).
    """
    defmacro attach(req, name \\ :http) do
      if GPUI.Stub.__stubs_enabled__(__CALLER__) do
        quote do
          case GPUI.Stub.Req.__options__(unquote(name)) do
            [] -> unquote(req)
            opts -> Req.merge(unquote(req), opts)
          end
        end
      else
        req
      end
    end

    @doc false
    @spec __options__(atom()) :: keyword()
    def __options__(name) when is_atom(name) do
      if GPUI.Stub.__active__?(name), do: [plug: {Req.Test, {__MODULE__, name}}], else: []
    end

    @impl GPUI.Stub
    def init(spec), do: init_for(:http, spec)

    @impl GPUI.Stub
    def terminate(%{key: key}) do
      Owner.unregister(key, self())
    end

    def terminate(_state), do: :ok

    @doc false
    @spec init_for(atom(), term()) :: {:ok, map()} | {:error, String.t()}
    def init_for(name, spec) when is_atom(name) do
      worker = self()

      with {:ok, plug} <- build_plug(name, worker, spec),
           :ok <- Owner.register({__MODULE__, name}, worker, plug) do
        {:ok, %{name: name, key: {__MODULE__, name}}}
      end
    end

    defp build_plug(name, worker, fun) when is_function(fun, 1) do
      {:ok,
       fn conn ->
         resp = fun.(conn)
         record(name, worker, conn, %{status: resp.status})
         resp
       end}
    end

    defp build_plug(name, worker, %{"routes" => routes}) when is_list(routes) do
      with :ok <- validate_routes(routes) do
        {:ok, fn conn -> dispatch_routes(name, worker, conn, routes) end}
      end
    end

    defp build_plug(name, worker, %{} = response) do
      with :ok <- validate_response(response) do
        {:ok, fn conn -> send_response(name, worker, conn, response) end}
      end
    end

    defp build_plug(_name, _worker, other) do
      {:error,
       "GPUI.Stub.Req expects a response map, %{\"routes\" => [...]} or a 1-arity plug " <>
         "function, got: #{inspect(other)}"}
    end

    defp validate_routes(routes) do
      Enum.reduce_while(routes, :ok, fn
        %{} = route, :ok ->
          case validate_response(route) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end

        other, :ok ->
          {:halt, {:error, "each route must be a map, got: #{inspect(other)}"}}
      end)
    end

    defp validate_response(%{"error" => error}) when is_binary(error) do
      if Map.has_key?(@transport_errors, error) do
        :ok
      else
        known = @transport_errors |> Map.keys() |> Enum.sort() |> Enum.join(", ")
        {:error, "unknown transport error #{inspect(error)} (known: #{known})"}
      end
    end

    defp validate_response(%{"error" => other}),
      do: {:error, "transport error must be a string, got: #{inspect(other)}"}

    defp validate_response(_response), do: :ok

    defp dispatch_routes(name, worker, conn, routes) do
      case Enum.find(routes, &route_matches?(&1, conn)) do
        nil ->
          resp = Plug.Conn.send_resp(conn, 404, "no matching stub route")
          record(name, worker, conn, %{status: 404})
          resp

        route ->
          send_response(name, worker, conn, route)
      end
    end

    defp route_matches?(route, conn) do
      method_match?(route["method"], conn.method) and
        path_match?(route["path"], conn.request_path) and
        host_match?(route["host"], conn.host)
    end

    defp method_match?(nil, _method), do: true
    defp method_match?(wanted, actual), do: String.upcase(to_string(wanted)) == actual

    defp path_match?(nil, _path), do: true
    defp path_match?(wanted, actual), do: wanted == actual

    defp host_match?(nil, _host), do: true
    defp host_match?(wanted, actual), do: wanted == actual

    defp send_response(name, worker, conn, %{"error" => error}) do
      reason = Map.fetch!(@transport_errors, error)
      record(name, worker, conn, %{error: error})
      Req.Test.transport_error(conn, reason)
    end

    defp send_response(name, worker, conn, spec) do
      conn =
        conn
        |> put_status(spec["status"])
        |> put_headers(spec["headers"])

      resp =
        cond do
          Map.has_key?(spec, "json") -> Req.Test.json(conn, spec["json"])
          Map.has_key?(spec, "html") -> Req.Test.html(conn, to_string(spec["html"]))
          Map.has_key?(spec, "text") -> Req.Test.text(conn, to_string(spec["text"]))
          true -> Plug.Conn.send_resp(conn, conn.status || 200, to_string(spec["body"] || ""))
        end

      record(name, worker, conn, %{status: resp.status})
      resp
    end

    defp put_status(conn, status) when is_integer(status), do: Plug.Conn.put_status(conn, status)
    defp put_status(conn, _none), do: conn

    defp put_headers(conn, %{} = headers) do
      Enum.reduce(headers, conn, fn {k, v}, acc ->
        Plug.Conn.put_resp_header(acc, String.downcase(to_string(k)), to_string(v))
      end)
    end

    defp put_headers(conn, _none), do: conn

    defp record(name, worker, conn, result) do
      args = [conn.method, conn.request_path, conn.query_string]
      GPUI.Stub.record_call(name, worker, :request, args, result)
    end
  end
end
