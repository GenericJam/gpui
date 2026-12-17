defmodule Mix.Tasks.Gpui.Test.Native do
  @moduledoc """
  Runs the deterministic native test suite (`use GPUI.Test, native: ...`).

      mix gpui.test.native
      mix gpui.test.native apps/gpui_native/test/test/gpui/test/native/controls_test.exs

  Like `mix gpui.test.e2e`, it runs from the repository root and takes paths relative to
  it; with no arguments it runs every test under `apps/gpui_native/test/test/gpui/test/native`.
  Arguments replace that path and go to `mix test` as given. The tests run with
  `MIX_ENV=test` and `MIX_TARGET=native_test`, so their NIF builds apart from ordinary
  test builds.
  """
  use Mix.Task

  @shortdoc "Runs deterministic native renderer tests"
  @suite "apps/gpui_native/test/test/gpui/test/native"

  @impl Mix.Task
  def run(args) do
    test_args = if args == [], do: [@suite], else: args
    run!("mix", ["test" | test_args] ++ ["--include", "native"])
  end

  defp run!(executable, args) do
    {_output, status} =
      System.cmd(executable, args,
        cd: GPUI.Maintainer.Paths.root(),
        into: IO.stream(),
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "test"}, {"MIX_TARGET", "native_test"}]
      )

    if status != 0,
      do: Mix.raise("#{executable} #{Enum.join(args, " ")} failed")
  end
end
