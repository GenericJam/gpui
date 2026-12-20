defmodule GPUI.StubTest do
  use GPUI.Test, async: false

  require GPUI.Stub
  require GPUI.Stub.Req

  defmodule FakeDevice do
    use GPUI.Stub,
      name: :fake_device,
      doc: "Simulated device link",
      scenarios: ["empty", "paired"]

    @impl GPUI.Stub
    def init("empty"), do: {:ok, %{devices: [], calls: 0}}
    def init("paired"), do: {:ok, %{devices: ["Pixel"], calls: 0}}
    def init(%{"devices" => list}) when is_list(list), do: {:ok, %{devices: list, calls: 0}}
    def init(other), do: {:error, "unknown scenario #{inspect(other)}"}

    @impl GPUI.Stub
    def handle_call(:list_devices, [], state) do
      {:reply, {:ok, state.devices}, %{state | calls: state.calls + 1}}
    end

    def handle_call(:ping, [tag], state) do
      {:reply, {:pong, tag, state.calls}, %{state | calls: state.calls + 1}}
    end

    def handle_call(:passthrough_me, _args, _state), do: :passthrough

    def handle_call(:reenter, _args, state) do
      result = GPUI.Stub.call(:fake_device, :list_devices, [], fn -> :real end)
      {:reply, result, state}
    end

    def handle_call(:reenter_other, _args, state) do
      result = GPUI.Stub.call(:unregistered_other, :op, [], fn -> :real end)
      {:reply, result, state}
    end

    @impl GPUI.Stub
    def handle_emit("arrived", %{"item" => item}, state) do
      {:emit, [{:device_event, self(), {:arrived, item}}], state}
    end

    def handle_emit("batch", %{"items" => items}, state) do
      msgs = Enum.map(items, &{:device_event, self(), {:arrived, &1}})
      {:emit, msgs, state}
    end

    def handle_emit(event, _args, _state), do: {:error, "unknown emit #{inspect(event)}"}
  end

  defmodule FakeClock do
    use GPUI.Stub, name: :fake_clock, doc: "Fixed time"

    @impl GPUI.Stub
    def init(ms) when is_integer(ms), do: {:ok, ms}

    @impl GPUI.Stub
    def handle_call(:now, [], ms), do: {:reply, ms, ms}
  end

  defp seam_list_devices do
    GPUI.Stub.call(:fake_device, :list_devices, [], fn -> {:real, :devices} end)
  end

  defp seam_ping(tag) do
    GPUI.Stub.call(:fake_device, :ping, [tag], fn -> {:real_pong, tag} end)
  end

  defp seam_passthrough do
    GPUI.Stub.call(:fake_device, :passthrough_me, [], fn -> :real_passthrough end)
  end

  describe "registry activation" do
    test "does not start when GPUI_INSPECT is off and seams pass through" do
      prev_env = System.get_env("GPUI_INSPECT")
      prev_cfg = Application.get_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT")
      Application.delete_env(:gpui, :inspect)

      on_exit(fn ->
        if prev_env, do: System.put_env("GPUI_INSPECT", prev_env)
        if prev_cfg != nil, do: Application.put_env(:gpui, :inspect, prev_cfg)
      end)

      assert :ignore == GPUI.Stub.start_link(fakes: [FakeDevice])
      refute GPUI.Stub.running?()
      assert {:real, :devices} == seam_list_devices()
      assert :ok == GPUI.Stub.sink(:fake_device, self())
    end

    test "starts with GPUI_INSPECT=1" do
      prev_env = System.get_env("GPUI_INSPECT")
      System.put_env("GPUI_INSPECT", "1")

      on_exit(fn ->
        if prev_env,
          do: System.put_env("GPUI_INSPECT", prev_env),
          else: System.delete_env("GPUI_INSPECT")
      end)

      _sup = start_supervised!({GPUI.Stub, fakes: [FakeDevice]})
      assert GPUI.Stub.running?()

      assert [%{name: :fake_device, doc: "Simulated device link", active: false}] =
               GPUI.Stub.list()
    end
  end

  describe "seam dispatch, call log, reset, and passthrough" do
    setup do
      _sup = start_supervised!({GPUI.Stub, enabled: true, fakes: [FakeDevice, FakeClock]})
      :ok
    end

    test "inactive and unregistered seams pass through to real_fun" do
      assert {:real, :devices} == seam_list_devices()
      assert :real_unknown == GPUI.Stub.call(:never_registered, :op, [], fn -> :real_unknown end)
    end

    test "active fake answers calls, passes through :passthrough, and logs calls" do
      assert %{name: :fake_device, active: true, with: "paired"} =
               GPUI.Stub.enable("fake_device", "paired")

      assert {:ok, ["Pixel"]} == seam_list_devices()
      assert {:pong, :hello, 1} == seam_ping(:hello)
      assert :real_passthrough == seam_passthrough()

      calls = GPUI.Stub.calls(:fake_device)
      assert length(calls) == 2

      assert [
               %{fun: :list_devices, args: [], result: {:ok, ["Pixel"]}, at_ms: t1},
               %{fun: :ping, args: [:hello], result: {:pong, :hello, 1}, at_ms: t2}
             ] = calls

      assert is_integer(t1) and is_integer(t2) and t2 >= t1
      assert [%{fun: :ping}] = GPUI.Stub.calls(:fake_device, fun: :ping)
      assert [%{fun: :ping}] = GPUI.Stub.calls("fake_device", fun: "ping")
    end

    test "call log caps at the last 200 entries per stub" do
      GPUI.Stub.enable(:fake_device, "empty")

      for i <- 1..235 do
        seam_ping(i)
      end

      calls = GPUI.Stub.calls(:fake_device)
      assert length(calls) == 200
      assert hd(calls).args == [36]
      assert List.last(calls).args == [235]
    end

    test "reset disables one stub or all stubs and clears their call logs" do
      GPUI.Stub.enable(:fake_device, "paired")
      GPUI.Stub.enable(:fake_clock, 42_000)

      assert {:ok, ["Pixel"]} == seam_list_devices()
      assert 42_000 == GPUI.Stub.call(:fake_clock, :now, [], fn -> 0 end)

      assert %{name: :fake_device, active: false, reset: true} = GPUI.Stub.reset("fake_device")
      assert {:real, :devices} == seam_list_devices()
      assert GPUI.Stub.calls(:fake_device) == []
      assert 42_000 == GPUI.Stub.call(:fake_clock, :now, [], fn -> 0 end)

      assert %{reset: true, stubs: [:fake_clock, :fake_device]} = GPUI.Stub.reset_all()
      assert 0 == GPUI.Stub.call(:fake_clock, :now, [], fn -> 0 end)
      assert GPUI.Stub.calls(:fake_clock) == []
    end

    test "list reports name, doc, scenarios, with, active, calls and supports clear" do
      GPUI.Stub.enable(:fake_device, %{"devices" => ["A"]})
      seam_list_devices()

      assert [
               %{
                 name: :fake_device,
                 doc: "Simulated device link",
                 scenarios: ["empty", "paired"],
                 active: true,
                 with: %{"devices" => ["A"]},
                 calls: [%{fun: :list_devices}]
               }
             ] = GPUI.Stub.list(name: "fake_device", clear: true)

      assert [%{name: :fake_device, calls: []}] = GPUI.Stub.list(name: "fake_device")
    end

    test "re-entering a seam from inside a fake raises ReentryError" do
      GPUI.Stub.enable(:fake_device, "empty")

      assert_raise GPUI.Stub.ReentryError,
                   ~r/cannot re-enter seam :fake_device\.list_devices\/0/,
                   fn ->
                     GPUI.Stub.call(:fake_device, :reenter, [], fn -> :real end)
                   end

      assert_raise GPUI.Stub.ReentryError,
                   ~r/cannot re-enter seam :unregistered_other\.op\/0/,
                   fn ->
                     GPUI.Stub.call(:fake_device, :reenter_other, [], fn -> :real end)
                   end

      # Worker stays alive and responsive after the error.
      assert {:ok, []} == seam_list_devices()
    end
  end

  describe "sinks and emit" do
    setup do
      _sup = start_supervised!({GPUI.Stub, enabled: true, fakes: [FakeDevice]})
      :ok
    end

    test "emit delivers messages to the registered sink" do
      GPUI.Stub.sink(:fake_device, self())
      GPUI.Stub.enable(:fake_device, "paired")

      assert %{name: :fake_device, emitted: "arrived", count: 1} =
               GPUI.Stub.emit("fake_device", "arrived", %{"item" => "page-1"})

      assert_receive {:device_event, worker_pid, {:arrived, "page-1"}}
      assert is_pid(worker_pid)

      assert %{count: 2} =
               GPUI.Stub.emit("fake_device", "batch", %{"items" => ["p1", "p2"]})

      assert_receive {:device_event, _, {:arrived, "p1"}}
      assert_receive {:device_event, _, {:arrived, "p2"}}
    end

    test "emit fails clearly when inactive, without a sink, or with a dead sink" do
      assert_raise ArgumentError, ~r/is not active/, fn ->
        GPUI.Stub.emit("fake_device", "arrived", %{"item" => "x"})
      end

      GPUI.Stub.enable(:fake_device, "empty")

      assert_raise ArgumentError, ~r/has no registered sink/, fn ->
        GPUI.Stub.emit("fake_device", "arrived", %{"item" => "x"})
      end

      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, :normal}
      GPUI.Stub.sink(:fake_device, dead)

      assert_raise ArgumentError, ~r/has no registered sink|is no longer alive/, fn ->
        GPUI.Stub.emit("fake_device", "arrived", %{"item" => "x"})
      end
    end
  end

  describe "GPUI_STUBS boot activation and JSON atom safety" do
    test "GPUI_STUBS activates fakes when the registry starts" do
      env = JSON.encode!(%{"fake_device" => %{"devices" => ["BootPhone"]}, "fake_clock" => 999})

      _sup =
        start_supervised!(
          {GPUI.Stub, enabled: true, fakes: [FakeDevice, FakeClock], env_stubs: env}
        )

      assert {:ok, ["BootPhone"]} == seam_list_devices()
      assert 999 == GPUI.Stub.call(:fake_clock, :now, [], fn -> 0 end)
    end

    test "unknown stub names, JSON keys, and emit events from outside never create atoms" do
      _sup = start_supervised!({GPUI.Stub, enabled: true, fakes: [FakeDevice]})
      GPUI.Stub.sink(:fake_device, self())

      unique = "never_an_atom_#{System.unique_integer([:positive])}"
      unknown_stub = "stub_#{unique}"
      unknown_event = "event_#{unique}"
      unknown_key = "key_#{unique}"

      assert_raise ArgumentError, ~r/unknown stub/, fn ->
        GPUI.Stub.enable(unknown_stub, "empty")
      end

      GPUI.Stub.enable("fake_device", %{"devices" => [unknown_key]})

      assert_raise ArgumentError, ~r/unknown emit/, fn ->
        GPUI.Stub.emit("fake_device", unknown_event, %{unknown_key => "val"})
      end

      for str <- [unknown_stub, unknown_event, unknown_key] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(str) end
      end
    end
  end

  describe "production compile-out" do
    test "GPUI.Stub.call compiles directly to real_fun.() when config :gpui, stubs: false" do
      _sup = start_supervised!({GPUI.Stub, enabled: true, fakes: [FakeDevice]})
      GPUI.Stub.enable(:fake_device, "paired")

      prev = Application.get_env(:gpui, :stubs)
      Application.put_env(:gpui, :stubs, false)

      mod = Module.concat(__MODULE__, :"ProdCompiled#{System.unique_integer([:positive])}")

      try do
        quoted =
          quote do
            defmodule unquote(mod) do
              require GPUI.Stub
              require GPUI.Stub.Req

              def run do
                GPUI.Stub.call(:fake_device, :list_devices, [], fn -> :compiled_out_real end)
              end

              def req_opts, do: GPUI.Stub.Req.options(:http)
            end
          end

        Code.compile_quoted(quoted)
      after
        if prev == nil,
          do: Application.delete_env(:gpui, :stubs),
          else: Application.put_env(:gpui, :stubs, prev)
      end

      # Even though :fake_device is active, the prod-compiled seam runs real_fun directly.
      assert :compiled_out_real == mod.run()
      assert [] == mod.req_opts()
      assert GPUI.Stub.calls(:fake_device) == []
    end
  end

  describe "GPUI.Test helpers" do
    test "GPUI.Test.stub/3 and stub_calls/2 work without a pre-started registry" do
      refute GPUI.Stub.running?()

      stub(FakeDevice, "paired", sink: self())
      assert {:ok, ["Pixel"]} == seam_list_devices()
      assert [%{fun: :list_devices}] = stub_calls(:fake_device)
      assert [%{fun: :list_devices}] = stub_calls(FakeDevice, clear: true)
      assert [] = stub_calls(:fake_device)

      # Explicit name + module + with arity-3 form:
      stub(:fake_device, FakeDevice, %{"devices" => ["iPhone"]})
      assert {:ok, ["iPhone"]} == seam_list_devices()
    end
  end

  describe "GPUI.Stub.Req" do
    setup do
      {:ok, _} = Application.ensure_all_started(:req)
      _sup = start_supervised!({GPUI.Stub, enabled: true, fakes: [GPUI.Stub.Req]})
      :ok
    end

    test "answers HTTP requests via Req.Test and records calls" do
      assert [] == GPUI.Stub.Req.options(:http)

      GPUI.Stub.enable(:http, %{
        "routes" => [
          %{
            "method" => "GET",
            "path" => "/items",
            "status" => 200,
            "json" => %{"items" => ["A"]}
          },
          %{"method" => "POST", "path" => "/fail", "error" => "timeout"}
        ]
      })

      resp = Req.get!("https://example.test/items?page=1", GPUI.Stub.Req.options(:http))
      assert resp.status == 200
      assert resp.body == %{"items" => ["A"]}

      req = Req.new(url: "https://example.test/missing") |> GPUI.Stub.Req.attach(:http)
      assert {:ok, %{status: 404}} = Req.request(req)

      assert {:error, %Req.TransportError{reason: :timeout}} =
               Req.post(
                 "https://example.test/fail",
                 [retry: false] ++ GPUI.Stub.Req.options(:http)
               )

      calls = GPUI.Stub.calls(:http)
      assert length(calls) == 3

      assert [
               %{fun: :request, args: ["GET", "/items", "page=1"], result: %{status: 200}},
               %{fun: :request, args: ["GET", "/missing", ""], result: %{status: 404}},
               %{fun: :request, args: ["POST", "/fail", ""], result: %{error: "timeout"}}
             ] = calls
    end

    test "rejects unknown transport error without creating atoms" do
      bogus = "err_#{System.unique_integer([:positive])}"

      assert_raise ArgumentError, ~r/unknown transport error/, fn ->
        GPUI.Stub.enable(:http, %{"error" => bogus})
      end

      assert_raise ArgumentError, fn -> String.to_existing_atom(bogus) end
    end
  end
end
