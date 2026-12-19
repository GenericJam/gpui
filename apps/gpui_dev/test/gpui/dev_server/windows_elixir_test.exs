defmodule GPUI.DevServer.WindowsElixirTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Launcher.WindowsElixir

  # The Elixir installation running the tests, laid out as on Windows.
  @lib :elixir |> :code.lib_dir() |> to_string() |> Path.dirname() |> Path.expand()
  @bin Path.join(Path.dirname(@lib), "bin")
  @ebin Path.join(@lib, "elixir/ebin")

  test "mix.bat runs erl with the mix script and the arguments untouched" do
    code = ~s[IO.puts("boom: missing config"); System.halt(3)]

    assert {erl, args} =
             WindowsElixir.command(Path.join(@bin, "MIX.BAT"), ["run", "-e", code], %{
               "ELIXIR_ERL_OPTIONS" => "+S 2 -kernel shell_history enabled"
             })

    assert erl == System.find_executable("erl")

    assert args ==
             ~w(+S 2 -kernel shell_history enabled -noshell -elixir_root) ++
               [@lib, "-pa", @ebin, "-s", "elixir", "start_cli", "-extra"] ++
               [Path.join(@bin, "mix"), "run", "-e", code]
  end

  test "elixir.bat's options before the script become erl options; Elixir's are skipped" do
    args =
      ~w(-e 1 --sname app --cookie c --boot-var ROOT /r --hidden --logger-otp-reports true) ++
        ["--erl", "+P 100 -env A b", "--no-halt", "app.exs", "--sname", "ignored"]

    assert WindowsElixir.erl_args("/lib", args, []) ==
             ~w(-sname app -setcookie c -boot_var ROOT /r -hidden -logger handle_otp_reports true) ++
               ~w(-noshell -elixir_root /lib -pa /lib/elixir/ebin -s elixir start_cli) ++
               ~w(+P 100 -env A b -extra) ++ args
  end

  test "+iex leaves the CLI to IEx" do
    assert WindowsElixir.erl_args("/lib", ["+iex", "--erl", "-user elixir"], []) ==
             ~w(-noshell -elixir_root /lib -pa /lib/elixir/ebin -user elixir -extra +iex --erl) ++
               ["-user elixir"]
  end

  test "a launch env that unsets ELIXIR_ERL_OPTIONS passes no erl options" do
    assert {_erl, ["-noshell" | _]} =
             WindowsElixir.command(Path.join(@bin, "elixir.bat"), [], %{
               "ELIXIR_ERL_OPTIONS" => nil
             })
  end

  test "other programs and batch files aren't Elixir's" do
    assert WindowsElixir.command(Path.join(@bin, "build.bat"), [], %{}) == nil
    assert WindowsElixir.command("C:/no/elixir/bin/elixir.bat", [], %{}) == nil
  end
end
