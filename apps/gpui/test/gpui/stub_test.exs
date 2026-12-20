defmodule GPUI.StubTest do
  use GPUI.Test, async: false

  import ExUnit.CaptureLog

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

    def handle_call(:slow_reply, [notify_pid, delay_ms], state) do
      send(notify_pid, {:in_flight, self()})
      Process.sleep(delay_ms)
      {:reply, :slow_ok, state}
    end

    def handle_call(:block_forever, [notify_pid], state) do
      send(notify_pid, {:blocked, self()})

      receive do
        :never -> {:reply, :never, state}
      end
    end

    def handle_call(:bad_arith, _args, state) do
      {:reply, apply(Kernel, :-, ["1", 1]), state}
    end

    @impl GPUI.Stub
    def handle_emit("arrived", %{"item" => item}, state) do
      {:emit, [{:device_event, self(), {:arrived, item}}], state}
    end

    def handle_emit("batch", %{"items" => items}, state) do
      msgs = Enum.map(items, &{:device_event, self(), {:arrived, &1}})
      {:emit, msgs, state}
    end

    def handle_emit("bad_arith", _args, state) do
      {:emit, [apply(Kernel, :-, ["1", 1])], state}
    end

    def handle_emit("throw_val", _args, _state) do
      throw(:boom)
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

    test "reset drains accepted in-flight calls and cancels stuck calls without calling real_fun" do
      parent = self()
      real_called = :atomics.new(1, [])
      GPUI.Stub.enable(:fake_device, "empty")

      # Short in-flight call drains cleanly and does not pollute the post-reset log.
      task =
        Task.async(fn ->
          GPUI.Stub.call(:fake_device, :slow_reply, [parent, 60], fn ->
            :atomics.add(real_called, 1, 1)
            :real
          end)
        end)

      assert_receive {:in_flight, _worker}
      GPUI.Stub.reset(:fake_device)
      assert :slow_ok == Task.await(task, 2_000)
      assert :atomics.get(real_called, 1) == 0
      assert GPUI.Stub.calls(:fake_device) == []

      # Blocked in-flight call is cancelled with CancelledError, never falls through to real_fun.
      GPUI.Stub.enable(:fake_device, "empty")

      blocked =
        Task.async(fn ->
          try do
            GPUI.Stub.call(:fake_device, :block_forever, [parent], fn ->
              :atomics.add(real_called, 1, 1)
              :real
            end)
          rescue
            e in GPUI.Stub.CancelledError -> {:cancelled, Exception.message(e)}
          end
        end)

      assert_receive {:blocked, _worker}
      GPUI.Stub.reset(:fake_device)
      assert {:cancelled, msg} = Task.await(blocked, 3_000)
      assert msg =~ "was reset or stopped while block_forever/1 was in flight"
      assert :atomics.get(real_called, 1) == 0
    end

    test "failed re-enable keeps the previous active worker, ETS entry, log, and emit intact" do
      GPUI.Stub.sink(:fake_device, self())
      GPUI.Stub.enable(:fake_device, "paired")
      assert {:ok, ["Pixel"]} == seam_list_devices()

      assert_raise ArgumentError, ~r/init failed/, fn ->
        GPUI.Stub.enable(:fake_device, "invalid_scenario")
      end

      assert [%{name: :fake_device, active: true, with: "paired", calls: [%{fun: :list_devices}]}] =
               GPUI.Stub.list(name: :fake_device)

      assert {:ok, ["Pixel"]} == seam_list_devices()
      assert %{count: 1} = GPUI.Stub.emit(:fake_device, "arrived", %{"item" => "still-alive"})
      assert_receive {:device_event, _pid, {:arrived, "still-alive"}}
    end

    test "stale call records from a prior generation are discarded after reset or re-enable" do
      GPUI.Stub.enable(:fake_device, "empty")

      [{{:active, :fake_device}, _w1, _m1, _with1, gen1}] =
        :ets.lookup(:gpui_stubs, {:active, :fake_device})

      GPUI.Stub.enable(:fake_device, "paired")
      :ok = GPUI.Stub.record_call(:fake_device, gen1, :stale_op, [], :stale)
      assert GPUI.Stub.calls(:fake_device) == []

      assert {:ok, ["Pixel"]} == seam_list_devices()
      assert [%{fun: :list_devices}] = GPUI.Stub.calls(:fake_device)
    end

    test "calls_since/2 bounds results by both start and end cursors" do
      GPUI.Stub.enable(:fake_device, "empty")
      m0 = GPUI.Stub.call_mark()
      seam_ping(:first)
      m1 = GPUI.Stub.call_mark()
      seam_ping(:second)
      m2 = GPUI.Stub.call_mark()

      assert [%{fun: :ping, args: [:first]}] = GPUI.Stub.calls_since(m0, m1)
      assert [%{fun: :ping, args: [:second]}] = GPUI.Stub.calls_since(m1, m2)
    end

    test "unanticipated exceptions and throws in fake callbacks never crash Registry or lose sinks" do
      registry_pid = Process.whereis(GPUI.Stub.Registry)
      GPUI.Stub.sink(:fake_device, self())
      GPUI.Stub.enable(:fake_device, "paired")

      assert_raise ArithmeticError, fn ->
        GPUI.Stub.call(:fake_device, :bad_arith, [], fn -> :real end)
      end

      assert_raise ArithmeticError, fn ->
        GPUI.Stub.emit(:fake_device, "bad_arith", %{})
      end

      assert_raise ArgumentError, ~r/threw: :boom/, fn ->
        GPUI.Stub.emit(:fake_device, "throw_val", %{})
      end

      assert Process.whereis(GPUI.Stub.Registry) == registry_pid
      assert {:ok, ["Pixel"]} == seam_list_devices()
      assert %{count: 1} = GPUI.Stub.emit(:fake_device, "arrived", %{"item" => "ok"})
      assert_receive {:device_event, _pid, {:arrived, "ok"}}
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

    test "GPUI_STUBS ignores unregistered names with one warning and activates known fakes" do
      unique = System.unique_integer([:positive])
      missing_a = "missing_a_#{unique}"
      missing_b = "missing_b_#{unique}"

      put_env_with_restore("GPUI_INSPECT", "1")

      put_env_with_restore(
        "GPUI_STUBS",
        JSON.encode!(%{
          "fake_device" => "paired",
          missing_b => "none",
          missing_a => "none"
        })
      )

      log =
        capture_log(fn ->
          start_supervised!({GPUI.Stub, fakes: [FakeDevice]})
        end)

      assert log =~ "GPUI_STUBS: ignoring unregistered stubs"
      assert log =~ inspect(missing_a)
      assert log =~ inspect(missing_b)
      assert length(Regex.scan(~r/GPUI_STUBS: ignoring unregistered/, log)) == 1

      assert {:ok, ["Pixel"]} == seam_list_devices()

      for str <- [missing_a, missing_b] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(str) end
      end

      assert_raise ArgumentError, ~r/unknown stub/, fn ->
        GPUI.Stub.enable(missing_a, "none")
      end
    end

    test "no fakes registered starts inert regardless of GPUI_STUBS and keeps runtime enable strict" do
      missing = "absent_fake_#{System.unique_integer([:positive])}"
      put_env_with_restore("GPUI_INSPECT", "1")
      put_env_with_restore("GPUI_STUBS", JSON.encode!(%{missing => "none"}))

      log =
        capture_log(fn ->
          start_supervised!({GPUI.Stub, fakes: []})
        end)

      assert log =~ "GPUI_STUBS: ignoring unregistered stub"
      assert log =~ inspect(missing)
      assert log =~ "(none registered)"
      assert length(Regex.scan(~r/GPUI_STUBS: ignoring unregistered/, log)) == 1

      assert GPUI.Stub.list() == []
      assert {:real, :devices} == seam_list_devices()

      assert_raise ArgumentError, fn -> String.to_existing_atom(missing) end

      assert_raise ArgumentError, ~r/unknown stub .* \(none registered\)/, fn ->
        GPUI.Stub.enable(missing, "none")
      end
    end

    test "no fakes registered ignores malformed GPUI_STUBS with a warning" do
      put_env_with_restore("GPUI_INSPECT", "1")
      put_env_with_restore("GPUI_STUBS", "{not valid json")

      log =
        capture_log(fn ->
          start_supervised!({GPUI.Stub, fakes: []})
        end)

      assert log =~ "GPUI_STUBS is not valid JSON"
      assert log =~ "no fakes are registered"
      assert GPUI.Stub.list() == []
      assert {:real, :devices} == seam_list_devices()
    end

    test "no fakes registered with no GPUI_STUBS starts inert and rejects runtime enable" do
      put_env_with_restore("GPUI_INSPECT", "1")
      put_env_with_restore("GPUI_STUBS", nil)

      start_supervised!({GPUI.Stub, fakes: []})

      assert GPUI.Stub.list() == []
      assert {:real, :devices} == seam_list_devices()

      assert_raise ArgumentError, ~r/unknown stub .* \(none registered\)/, fn ->
        GPUI.Stub.enable("phone_link", "none")
      end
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

    test "supervises Req.Test owner and restores private mode when HTTP stubbing ends" do
      GPUI.Stub.enable(:http, %{"status" => 200, "text" => "stubbed"})
      owner_pid = Process.whereis(GPUI.Stub.Req.Owner)
      assert is_pid(owner_pid)
      assert Process.alive?(owner_pid)

      assert Req.get!("https://example.test/ok", GPUI.Stub.Req.options(:http)).body == "stubbed"

      # Resetting the last active HTTP stub releases Req.Test back to private mode so
      # ordinary Req.Test.stub/2 calls from other processes succeed without :not_shared_owner.
      GPUI.Stub.reset(:http)

      task =
        Task.async(fn ->
          Req.Test.stub(:ordinary_test_stub, fn conn -> Req.Test.text(conn, "private-ok") end)
          Req.get!("https://example.test/p", plug: {Req.Test, :ordinary_test_stub}).body
        end)

      assert "private-ok" == Task.await(task, 2_000)

      # Re-enabling and stopping the stub supervisor also stops the supervised owner and
      # releases shared mode.
      GPUI.Stub.enable(:http, %{"status" => 200, "text" => "again"})
      ref = Process.monitor(Process.whereis(GPUI.Stub.Req.Owner))
      stop_supervised!(GPUI.Stub)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      task2 =
        Task.async(fn ->
          Req.Test.stub(:after_stop_stub, fn conn -> Req.Test.text(conn, "after-stop") end)
          Req.get!("https://example.test/p2", plug: {Req.Test, :after_stop_stub}).body
        end)

      assert "after-stop" == Task.await(task2, 2_000)
    end
  end

  defp put_env_with_restore(key, value) do
    prev = System.get_env(key)

    if value == nil,
      do: System.delete_env(key),
      else: System.put_env(key, value)

    on_exit(fn ->
      if prev == nil,
        do: System.delete_env(key),
        else: System.put_env(key, prev)
    end)
  end
end
