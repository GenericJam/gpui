defmodule GPUI.DevServer.SmokeE2ETest do
  # Records a trace of the controlled-form example driven over MCP, then replays the
  # flow it wrote with `mix gpui.smoke`, as is and broken.
  use ExUnit.Case, async: false

  alias GPUI.DevServer.{Launcher, MCP, Smoke}

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag timeout: 900_000

  @root Path.expand("../../../..", __DIR__)
  @command "mix run --no-halt apps/gpui/examples/getting_started/04_controlled_form.exs"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    tmp = Path.join(System.tmp_dir!(), "gpui-smoke-e2e-#{System.unique_integer([:positive])}")
    on_exit(fn -> Mix.shell(shell) end)
    on_exit(fn -> File.rm_rf(tmp) end)
    %{tmp: tmp}
  end

  defp tool!(name, arguments) do
    reply =
      MCP.handle(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => Map.put(arguments, "app", "form")}
      })

    %{"result" => %{"isError" => error?, "content" => [%{"text" => text} | _]}} = reply
    {if(error?, do: :error, else: :ok), if(error?, do: text, else: JSON.decode!(text))}
  end

  defp smoke(args, tmp) do
    Mix.Tasks.Gpui.Smoke.run(
      [
        "--command",
        @command,
        "--cwd",
        @root,
        "--env",
        "RUST_FONTCONFIG_DLOPEN=1",
        "--timeout",
        "600000",
        "--artifacts-dir",
        Path.join(tmp, "artifacts")
      ] ++ args
    )
  end

  test "a trace recorded over MCP replays with mix gpui.smoke; a broken flow fails at its step",
       %{tmp: tmp} do
    trace = Path.join(tmp, "trace")

    {:ok, sup} =
      Supervisor.start_link([{Phoenix.PubSub, name: GPUI.DevServer.PubSub}, Launcher],
        strategy: :one_for_one
      )

    try do
      assert {:ok, %{status: :running}} =
               Launcher.launch(%{
                 "command" => @command,
                 "cwd" => @root,
                 "env" => %{"RUST_FONTCONFIG_DLOPEN" => "1"},
                 "name" => "form",
                 "timeout" => 600_000
               })

      assert {:ok, %{"dir" => ^trace}} =
               tool!("trace_start", %{"path" => trace, "name" => "save profile"})

      name = %{"role" => "textbox", "name" => "Display name"}
      assert {:ok, %{"snapshot" => snapshot}} = tool!("aria_snapshot", %{})
      assert snapshot =~ "Display name"
      assert {:ok, _} = tool!("fill", %{"target" => name, "text" => "Grace Hopper"})

      assert {:ok, %{"pass" => true}} =
               tool!("expect", %{"target" => %{"text" => "Unsaved"}, "visible" => true})

      assert {:ok, _} = tool!("uncheck", %{"target" => "notifications"})
      assert {:ok, %{"effect" => %{"verdict" => verdict}}} = tool!("click", %{"target" => "save"})
      assert verdict =~ "changed"
      assert {:error, _} = tool!("click", %{"target" => "nowhere", "timeout" => 300})

      assert {:ok, %{"pass" => true}} =
               tool!("expect", %{
                 "target" => %{"text" => "Saved", "exact" => true},
                 "visible" => true
               })

      assert {:ok, %{"steps" => 7, "failed" => 1, "flow" => flow, "screenshots" => shots}} =
               tool!("trace_stop", %{})

      # A development build: every action and assertion has its before and after.
      assert shots == 12
      assert File.exists?(Path.join(trace, "shots/0002-after.png"))
      assert File.read!(Path.join(trace, "index.html")) =~ ~s(<img src="shots/0002-before.png")

      assert {:ok, %{steps: recorded, ended: %{"reason" => "stopped"}}} =
               GPUI.Inspector.Trace.read(trace)

      assert Enum.map(recorded, & &1["cmd"]) ==
               ~w(aria_snapshot fill expect uncheck click click expect)

      assert %{"name" => "save profile", "steps" => steps} =
               flow |> File.read!() |> JSON.decode!()

      assert Enum.map(steps, & &1["cmd"]) == ~w(fill expect uncheck click expect)

      Launcher.stop("form")
    after
      Supervisor.stop(sup)
    end

    junit = Path.join(tmp, "smoke.xml")
    smoke(["--junit", junit, Path.join(trace, "flow.json")], tmp)
    assert receive_output() =~ "All 1 flow(s) passed and the app held up."
    {xml, _} = :xmerl_scan.file(String.to_charlist(junit), quiet: true)

    assert [{:xmlAttribute, _, _, _, _, _, _, _, ~c"0", _}] =
             :xmerl_xpath.string(~c"/testsuites/@failures", xml)

    # The same flow expecting what the app never shows fails at that step.
    steps = Path.join(trace, "flow.json") |> File.read!() |> JSON.decode!() |> Map.fetch!("steps")
    broken = Path.join(tmp, "broken.json")

    File.write!(
      broken,
      JSON.encode!(%{
        "name" => "broken",
        "steps" =>
          List.replace_at(steps, 4, %{
            "cmd" => "expect",
            "args" => %{
              "target" => %{"text" => "Published"},
              "visible" => true,
              "timeout" => 1000
            }
          })
      })
    )

    error = assert_raise Mix.Error, fn -> smoke([broken], tmp) end
    assert error.message =~ ~s(broken: step 5 (expect {)
    assert error.message =~ "Published"
    trace = Smoke.trace_dir(Path.join(tmp, "artifacts"), broken, "broken", 1)
    assert File.exists?(Path.join(trace, "index.html"))
  end

  test "a step that never finishes is stopped at the step timeout and fails its flow, named",
       %{tmp: tmp} do
    stuck = Path.join(tmp, "stuck.json")
    File.mkdir_p!(tmp)

    File.write!(
      stuck,
      JSON.encode!(%{
        "name" => "stuck",
        "steps" => [
          %{"cmd" => "settle", "args" => %{}},
          %{"cmd" => "eval", "args" => %{"code" => "Process.sleep(:infinity)"}},
          %{"cmd" => "settle", "args" => %{}}
        ]
      })
    )

    error =
      assert_raise Mix.Error, fn ->
        smoke([stuck, "--headless", "--step-timeout", "2000"], tmp)
      end

    assert error.message =~ ~s[stuck: step 2 (eval {"code":"Process.sleep(:infinity)"}) failed: ]
    assert error.message =~ "didn't finish within 2000 ms"
    assert receive_output() =~ "✗ stuck"

    # The failed flow's trace keeps the step that ran out of time, as failed.
    trace = Smoke.trace_dir(Path.join(tmp, "artifacts"), stuck, "stuck", 1)
    assert {:ok, %{steps: [%{"cmd" => "settle"}, timed_out]}} = GPUI.Inspector.Trace.read(trace)
    assert %{"cmd" => "eval", "ok" => false, "error" => "the step didn't finish" <> _} = timed_out
  end

  defp receive_output do
    Stream.repeatedly(fn ->
      receive do
        {:mix_shell, :info, [line]} -> line
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.join("\n")
  end
end
