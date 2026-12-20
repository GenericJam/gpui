defmodule GPUI.Native.StubsE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.TestSupport.Desktop.HeadlessProcess

  import HeadlessProcess, only: [request!: 2, request!: 3]

  @moduletag :e2e
  @moduletag timeout: 240_000

  setup do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-stubs-e2e-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)
    %{id: id, tmp: tmp}
  end

  test "stub with, emit to sink, click seam with effect.stub_calls, and expect stub called", %{
    id: id,
    tmp: tmp
  } do
    wire = HeadlessProcess.start!("GPUI Stubs E2E #{id}", tmp, app: "stubs_app.exs")
    request!(wire, "settle")

    assert %{"pass" => true} =
             request!(wire, "expect", %{
               "target" => "boot",
               "text" => "Boot: real",
               "exact" => true
             })

    assert %{"active" => true, "name" => "sensor"} =
             request!(wire, "stub", %{"name" => "sensor", "with" => %{"label" => "Demo"}})

    assert %{"emitted" => "reading", "count" => 1} =
             request!(wire, "stub", %{
               "name" => "sensor",
               "emit" => "reading",
               "args" => %{"value" => "42.5C"}
             })

    assert %{"pass" => true} =
             request!(wire, "expect", %{
               "target" => "reading",
               "text" => "Reading: 42.5C",
               "exact" => true
             })

    click_reply =
      request!(wire, "click", %{"target" => %{"role" => "button", "name" => "Acknowledge"}})

    assert [%{"name" => "sensor", "fun" => "ack", "args" => ["42.5C"]}] =
             click_reply["effect"]["stub_calls"]

    assert %{"pass" => true} =
             request!(wire, "expect", %{
               "target" => "ack-status",
               "text" => "Ack: acked:42.5C",
               "exact" => true
             })

    assert %{"pass" => true, "observed" => %{"count" => 1}} =
             request!(wire, "expect", %{
               "stub" => %{"name" => "sensor", "called" => "ack", "times" => 1}
             })

    assert %{
             "stubs" => [
               %{
                 "name" => "sensor",
                 "doc" => "Simulated sensor feed for stubs E2E test",
                 "scenarios" => ["idle", "ready"],
                 "active" => true,
                 "calls" => [%{"fun" => "ack", "args" => ["42.5C"]}]
               }
             ]
           } = request!(wire, "stubs", %{"clear" => true})

    assert %{"stubs" => [%{"calls" => []}]} = request!(wire, "stubs")
  end

  test "GPUI_STUBS activates a fake from boot", %{id: id, tmp: tmp} do
    wire =
      HeadlessProcess.start!("GPUI Stubs Boot E2E #{id}", tmp,
        app: "stubs_app.exs",
        env: [{"GPUI_STUBS", ~s({"sensor":"ready"})}]
      )

    request!(wire, "settle")

    assert %{"pass" => true} =
             request!(wire, "expect", %{
               "target" => "boot",
               "text" => "Boot: Ready",
               "exact" => true
             })
  end
end
