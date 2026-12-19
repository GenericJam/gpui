defmodule Mix.Tasks.Gpui.Gen.FlowTest do
  @shortdoc "Writes an ExUnit test that replays a recorded flow"
  @moduledoc """
  Turns a recorded flow (`mix gpui.record`, a trace's `flow.json`, a smoke flow) into an
  ExUnit test driving the same steps through `GPUI.Inspector`
  (`GPUI.Inspector.Flow.Codegen`), as a browser test recorder's code generator writes a
  test file from a recording. The test starts the app as a supervised runtime on the
  native display, makes one `GPUI.Inspector` call per step with its target as the same
  locator, and keeps each `expect` as an assertion.

      mix gpui.gen.flow_test smoke/save_profile.json      # test/e2e/save_profile_test.exs
      mix gpui.gen.flow_test smoke/save_profile.json --app MyApp.App --module MyApp.ProfileTest
      mix gpui.gen.flow_test flow.json --out test/e2e/profile_test.exs --args '%{user: "ada"}'

  Run it as the project's other end-to-end tests, headless:
  `GPUI_HEADLESS=1 mix test --only e2e test/e2e/save_profile_test.exs`.

  ## Options

    * `--app MODULE` — the `GPUI.Application` the test starts (default: the project's
      one, when it has exactly one)
    * `--args EXPR` — Elixir source for its mount argument (default: none)
    * `--module MODULE` — the test module (default: the app's top namespace and the
      flow's name, `MyApp.SaveProfileTest`)
    * `--out PATH` — the test file (default `test/e2e/<flow name>_test.exs`)
    * `--force` — overwrite an existing file without asking
  """

  use Mix.Task

  alias GPUI.Inspector.Flow
  alias GPUI.Inspector.Flow.Codegen

  @switches [app: :string, args: :string, module: :string, out: :string, force: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, file} = parse!(args)
    flow = load!(file)
    out = opts[:out] || Path.join("test/e2e", Codegen.slug(flow.name) <> "_test.exs")
    source = generate!(flow, file, opts)

    if Mix.Generator.create_file(out, source, force: opts[:force] == true) do
      Mix.shell().info(
        "Run it with: GPUI_HEADLESS=1 mix test --only e2e #{Path.relative_to_cwd(out)}"
      )
    end
  end

  defp parse!(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [file], []} ->
        {opts, file}

      {_opts, _paths, [_ | _] = invalid} ->
        Mix.raise("unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")

      _no_single_file ->
        Mix.raise("usage: mix gpui.gen.flow_test FLOW.json [--app MODULE] [--out PATH]")
    end
  end

  defp load!(file) do
    case Flow.load(file) do
      {:ok, flow} -> flow
      {:error, message} -> Mix.raise(message)
    end
  end

  defp generate!(flow, file, opts) do
    Codegen.to_exunit(flow,
      app: opts[:app] || app!(),
      args: opts[:args],
      module: opts[:module],
      source: Path.relative_to_cwd(file)
    )
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  # The project's one `GPUI.Application` module.
  defp app! do
    Mix.Task.run("compile")
    otp_app = Mix.Project.config()[:app]

    modules =
      case otp_app && GPUI.Application.modules(otp_app) do
        {:ok, modules} -> modules
        _none -> []
      end

    case modules do
      [module] ->
        module

      [] ->
        Mix.raise("found no GPUI.Application module in this project; pass --app MODULE")

      several ->
        Mix.raise(
          "found several GPUI.Application modules (#{Enum.map_join(several, ", ", &inspect/1)}); " <>
            "pass --app MODULE"
        )
    end
  end
end
