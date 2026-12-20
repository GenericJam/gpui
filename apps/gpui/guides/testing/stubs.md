# Stubbing outside dependencies

An agent driving a running app (`GPUI.Inspector`, `mix gpui.smoke`, `mix gpui.server`)
often needs to exercise code paths backed by things outside the window: a device link,
an HTTP API, an external helper process, or a flaky disk. Without stubs, reaching those
states means ad-hoc `eval` calls against internal modules—which differ per app, can't be
replayed in recorded flows, and leave no call log.

`GPUI.Stub` gives every GPUI application one convention for faking outside dependencies:

- **Seams** (`GPUI.Stub.call/4` and `GPUI.Stub.sink/2`) mark where an outside dependency
  enters the app. In production builds (`config :gpui, stubs: false`, the default when
  `Mix.env() == :prod`), `GPUI.Stub.call/4` compiles directly to `real_fun.()` so
  production code has no stubbing footprint.
- **Named fakes** (`use GPUI.Stub`) live only in development and test code. They answer
  seam calls, emit the real message shapes into the app's sink, and record the last 200
  calls per stub.
- **Inspector & flow support**: `stub`, `stubs`, `effect.stub_calls`, and
  `expect {"stub": ...}` work over the inspector endpoint, MCP tools (`mix gpui.server`),
  `mix gpui.inspect`, traces, recordings, ExUnit codegen, and `mix gpui.smoke`.
- **Boot-time activation**: `GPUI_STUBS` enables fakes before sibling children start,
  for dependencies that connect or listen during `init/1`.

## 1. Mark seams in the application

Wrap calls to the outside dependency in `GPUI.Stub.call/4`, and register the process
that receives its asynchronous events with `GPUI.Stub.sink/2`:

```elixir
defmodule MyApp.DeviceLink do
  use GenServer
  require GPUI.Stub

  @impl GenServer
  def init(opts) do
    GPUI.Stub.sink(:device_link, self())

    {:ok, server} =
      GPUI.Stub.call(:device_link, :start, [opts], fn ->
        RealServer.start_link(opts)
      end)

    {:ok, %{server: server}}
  end

  def pair(server) do
    GPUI.Stub.call(:device_link, :open_pairing, [server], fn ->
      RealServer.open_pairing(server)
    end)
  end
end
```

When `GPUI_INSPECT=1` is not set (or when the stub is unregistered or inactive), a seam
does a single ETS lookup and runs the real function. In `MIX_ENV=prod` (or with
`config :gpui, stubs: false`), the macro expands straight to `real_fun.()`.

## 2. Write a fake module

Keep fake modules out of production builds (for example in `dev/support/` compiled only
when `Mix.env() != :prod`):

```elixir
defmodule MyApp.Stubs.DeviceLink do
  use GPUI.Stub,
    name: :device_link,
    doc: "Pretend devices; no TLS listener or mDNS",
    scenarios: ["none"]

  @impl GPUI.Stub
  def init("none"), do: {:ok, %{devices: []}}
  def init(%{"devices" => names}), do: {:ok, %{devices: names}}

  @impl GPUI.Stub
  def handle_call(:start, _args, state), do: {:reply, {:ok, self()}, state}

  def handle_call(:open_pairing, _args, state),
    do: {:reply, {:ok, %{code: "123456"}}, state}

  def handle_call(_fun, _args, _state), do: :passthrough

  @impl GPUI.Stub
  def handle_emit("connected", %{"device" => name}, state) do
    {:emit, [{:device, self(), {:connected, name}}], state}
  end
end
```

Each active fake runs in its own server process. Keep fake callbacks self-contained:
re-entering any `GPUI.Stub.call/4` seam from inside a fake raises
`GPUI.Stub.ReentryError`.

JSON coming from the inspector or `GPUI_STUBS` is never converted into atoms—your fake
matches on string keys and event names and constructs the app's real Elixir message
shapes itself.

## 3. Register fakes in the supervision tree

Add `{GPUI.Stub, fakes: [...]}` ahead of any child that calls a seam on startup:

```elixir
children =
  [
    {GPUI.Stub, fakes: stub_fakes()},
    MyApp.DeviceLink,
    MyApp.Window
  ]

defp stub_fakes do
  if Code.ensure_loaded?(MyApp.Stubs.DeviceLink),
    do: [MyApp.Stubs.DeviceLink],
    else: []
end
```

`GPUI.Stub` is harmless in `:prod` and may stay in the supervision tree in every
environment. When `config :gpui, stubs: false` (the default in `:prod`), `call/4`
compiles directly to `real_fun.()`. When inspection is off (`GPUI_INSPECT=1` and
`config :gpui, inspect: true` are both unset), `start_link/1` returns `:ignore`. Even if
a production release is started with `GPUI_INSPECT=1` and `GPUI_STUBS` naming fakes that
were compiled out, `GPUI.Stub` starts inert with no registered fakes, logs one warning
naming the ignored entries, and never fails supervisor startup.

## 4. Drive stubs from the inspector, CLI, and flows

### Booting with stubs active (`GPUI_STUBS`)

For dependencies that start during `init/1`, pass a JSON map of stub names to `with`
values in `GPUI_STUBS` (for example in `launch`'s `env` or `mix gpui.smoke --env`):

```sh
GPUI_INSPECT=1 GPUI_STUBS='{"device_link":"none"}' mix run --no-halt
```

Unknown or unregistered names in `GPUI_STUBS` log one warning naming them and are
ignored so startup never fails on fakes that are absent from the build. With no fakes
registered, invalid `GPUI_STUBS` values are warned about and ignored too. Explicit
runtime `stub` and `GPUI.Stub.enable/2` calls remain strict and report an error for
unknown names.

### Runtime commands

```sh
mix gpui.inspect stubs                                      # list stubs, status, and calls
mix gpui.inspect stubs device_link --clear                  # read one and clear its call log
mix gpui.inspect stub device_link with '{"devices":["A"]}'  # enable a fake
mix gpui.inspect stub device_link emit connected '{"device":"A"}'
mix gpui.inspect expect stub device_link open_pairing 1     # assert call count (retries)
mix gpui.inspect stub device_link reset                     # switch one fake off
mix gpui.inspect stub reset                                 # switch all fakes off
```

Every action (`click`, `fill`, `press`, ...) includes `stub_calls` in its `effect`,
listing seam calls answered by active fakes during that action.

### Flows, traces, and codegen

`stub` steps (and `stubs {"clear": true}`) are replayable in `GPUI.Inspector.Flow` and
kept in a trace's `flow.json` and in `mix gpui.record` sessions:

```json
{
  "name": "device connects and pairs",
  "steps": [
    {"cmd": "stub", "args": {"name": "device_link", "with": {"devices": ["Pixel"]}}},
    {"cmd": "stub", "args": {"name": "device_link", "emit": "connected", "args": {"device": "Pixel"}}},
    {"cmd": "expect", "args": {"target": {"text": "Pixel"}, "visible": true}},
    {"cmd": "click", "args": {"target": {"role": "button", "name": "Pair"}}},
    {"cmd": "expect", "args": {"stub": {"name": "device_link", "called": "open_pairing", "times": 1}}}
  ]
}
```

`GPUI.Inspector.Flow.run/3` resets every stub before and after each flow so flows
sharing one `mix gpui.smoke` instance stay independent. `GPUI.Inspector.Flow.Codegen`
(`mix gpui.gen.flow_test`) turns `stub`, `stubs {"clear": true}`, and
`expect {"stub": ...}` into `GPUI.Inspector` calls.

## 5. Unit tests with `GPUI.Test`

In ExUnit tests, use `GPUI.Test.stub/3` and `GPUI.Test.stub_calls/2`. `stub/3` starts
the registry if needed and resets the stub automatically on test exit:

```elixir
defmodule MyApp.DeviceLinkTest do
  use GPUI.Test, async: false

  test "pairs via stub" do
    stub(MyApp.Stubs.DeviceLink, "none", sink: self())
    assert {:ok, %{code: "123456"}} = MyApp.DeviceLink.pair(:fake)
    assert [%{fun: :open_pairing}] = stub_calls(:device_link)
  end
end
```

## 6. Stubbing HTTP requests with `GPUI.Stub.Req`

When `:req` (and `:plug`) are installed, GPUI compiles `GPUI.Stub.Req`, a ready-made
stub backed by `Req.Test`:

```elixir
# Supervision tree
{GPUI.Stub, fakes: [GPUI.Stub.Req]}

# In your HTTP client
require GPUI.Stub.Req
Req.get!("https://api.example.com/items", GPUI.Stub.Req.options(:http))
```

Enable it with a response map or route table:

```json
{"cmd": "stub", "args": {"name": "http", "with": {
  "routes": [
    {"method": "GET", "path": "/items", "status": 200, "json": {"items": ["A"]}},
    {"method": "POST", "path": "/fail", "error": "timeout"}
  ]
}}}
```

Every stubbed request is recorded in `GPUI.Stub`'s call log as `:request` with
`[method, path, query]` and `%{status: status}` (or `%{error: reason}`), so
`expect {"stub": {"name": "http", "called": "request", "times": 1}}` works out of the
box. For multiple APIs, define named modules with `use GPUI.Stub.Req, name: :billing`.
In production builds (`config :gpui, stubs: false`), `GPUI.Stub.Req.options/1` compiles
to `[]` and `GPUI.Stub.Req.attach/2` compiles to the request unchanged.
