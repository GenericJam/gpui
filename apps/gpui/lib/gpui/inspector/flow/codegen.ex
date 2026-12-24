defmodule GPUI.Inspector.Flow.Codegen do
  @moduledoc """
  Turns a flow (`GPUI.Inspector.Flow`) into an ExUnit test that drives the same steps
  through `GPUI.Inspector`, as a browser test recorder's code generator writes a test
  file from a recording. `mix gpui.gen.flow_test` (in `gpui_dev`) writes one from a
  flow file.

  The test starts the app the way the repository's desktop tests do, as a supervised
  `GPUI.Runtime` on the native display (`start_supervised!/1` with the app's
  `child_spec`), and makes one call per step in the flow's order:

    * actions become the `GPUI.Inspector` function of the same name with the step's
      target written as the same locator: an id, label or text stays a string, `[x, y]`
      becomes `{x, y}` and a selector a map in `GPUI.Inspector.Locator`'s key order
      (`%{role: "button", name: "Save"}`);
    * `expect` becomes `assert %{pass: true} = GPUI.Inspector.expect(...)`, so the test
      fails with the expectation's message (what was expected and what was observed
      last) at that step's line;
    * `clock`, environment changes (`ui_scale`, `text_scale`, `appearance`,
      `clipboard`), `perf` marks, `announcements` clears and `file_chooser` answers become
      their `GPUI.Inspector` calls; `eval` code is written into the test as it is (it
      runs with `runtime` bound, as the endpoint runs it);
    * steps that only look at the app (`aria_snapshot`, `find`, ...) are kept as
      comments. A step that changes or checks the app (`GPUI.Inspector.Flow.replayable?/2`)
      but that this module has no call for fails the conversion naming it, rather than
      becoming a comment the test silently skips.
  """

  alias GPUI.Inspector.{Flow, Locator}

  @option_keys ~w(button click_count modifiers exact force timeout window)
  @expect_option_keys @option_keys -- ["exact"]
  @target_only ~w(dblclick hover clear check uncheck focus scroll_to move down up)
  @no_target ~w(blur activate close settle minimize restore maximize unmaximize)

  # Assertion kinds first, in `GPUI.Inspector.expect/4`'s order, then their options.
  @assertion_order ~w(text value visible hidden enabled disabled checked focused interaction
                      count assigns equals tab_order a11y announced perf stub screenshot)

  # The atoms a step's strings become, each from a known set: an unknown one fails the
  # conversion (as it fails the step) instead of making an atom from the flow's input.
  @functions Map.new(
               ~w(dblclick hover clear check uncheck focus scroll_to move down up blur activate
                  close settle ui_scale text_scale minimize restore maximize unmaximize)a,
               &{Atom.to_string(&1), &1}
             )
  @options Map.new(
             ~w(button click_count modifiers exact force timeout window option steps cancel
                hold repeat held release since clear mark slow_ms gc commit dead_keys selection
                distance duration touch by display name with emit args reset)a,
             &{Atom.to_string(&1), &1}
           )
  @assertions Map.new(
                ~w(text value visible hidden enabled disabled checked focused interaction count
                   assigns equals tab_order a11y announced perf stub screenshot max_diff_pixels
                   max_diff_pixel_ratio threshold mask animations caret update dir exact since)a,
                &{Atom.to_string(&1), &1}
              )
  @limits %{
    "perf" =>
      Map.new(
        ~w(max_frame_ms p95_frame_ms avg_frame_ms slow_frames min_frames memory_growth_mb
           beam_growth_mb since slow_ms)a,
        &{Atom.to_string(&1), &1}
      ),
    "a11y" => Map.new(~w(max rules exclude severity within pixels)a, &{Atom.to_string(&1), &1}),
    "stub" => Map.new(~w(name called times)a, &{Atom.to_string(&1), &1})
  }
  @modes %{"light" => :light, "dark" => :dark, "system" => :system}
  @carets %{"hide" => :hide, "initial" => :initial}
  @directions %{"left" => :left, "right" => :right, "up" => :up, "down" => :down}
  @clock_actions %{"pause" => :pause, "resume" => :resume, "finish" => :finish}

  @typedoc """
  Options: `:app` (required), the `GPUI.Application` module the test starts; `:args`,
  Elixir source for its mount argument (`"%{title: \\"Test\\"}"`), none by default;
  `:module`, the test module's name (default: the app's top namespace and the flow's
  name, `MyApp.SaveProfileTest`); `:source`, the flow file's path, named in the header.
  """
  @type option ::
          {:app, module() | String.t()}
          | {:args, String.t()}
          | {:module, module() | String.t()}
          | {:source, Path.t()}

  @doc """
  The formatted source of an ExUnit test module replaying `flow` (from `Flow.load/1` or
  `Flow.parse/2`); see the module documentation. Raises `ArgumentError` naming the step
  for an `eval` step whose code isn't Elixir, a step missing a required argument or with
  an assertion, `perf`/`a11y` limit, clock caret, appearance mode or swipe direction the
  inspector doesn't know, a step that changes or checks the app with no `GPUI.Inspector`
  call here, and for `:args` that aren't Elixir.
  """
  @spec to_exunit(Flow.t(), [option()]) :: String.t()
  def to_exunit(%{name: name, steps: steps}, opts) do
    app = opts |> Keyword.fetch!(:app) |> module_name()
    module = module_name(opts[:module] || default_module(app, name))

    body =
      steps
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {step, index} -> step(step, index, name) end)

    """
    #{header(name, opts[:source])}
    defmodule #{module} do
      use ExUnit.Case, async: false

      alias GPUI.Inspector

      @moduletag :e2e

      setup do
        %{runtime: start_supervised!(#{child_spec(app, opts[:args])})}
      end

      test #{inspect(name)}, %{runtime: runtime} do
    #{body}
      end
    end
    """
    |> Code.format_string!()
    |> IO.iodata_to_binary()
    |> Kernel.<>("\n")
  end

  @doc """
  The default test module for a flow named `name` testing `app`: the app's top namespace
  and the flow's name in CamelCase with `Test` (`MyApp.SaveProfileTest`).
  """
  @spec default_module(module() | String.t(), String.t()) :: String.t()
  def default_module(app, name) do
    [namespace | _] = app |> module_name() |> String.split(".")
    "#{namespace}.#{Macro.camelize(slug(name))}Test"
  end

  @doc "The flow's name as a file name: lowercase words joined by underscores."
  @spec slug(String.t()) :: String.t()
  def slug(name) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")

    cond do
      slug == "" -> "flow"
      slug =~ ~r/^[0-9]/ -> "flow_" <> slug
      true -> slug
    end
  end

  defp module_name(module) when is_atom(module), do: inspect(module)

  defp module_name(module) when is_binary(module) do
    name = String.trim_leading(module, "Elixir.")

    if name =~ ~r/^[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*$/,
      do: name,
      else: raise(ArgumentError, "#{inspect(module)} is not a module name")
  end

  defp header(name, nil),
    do: "# Generated from the GPUI flow #{inspect(name)}.\n" <> run_hint()

  defp header(_name, source),
    do: "# Generated from the GPUI flow #{source}.\n" <> run_hint()

  defp run_hint,
    do: "# Run it with the windows kept off the screen: GPUI_HEADLESS=1 mix test --only e2e"

  defp child_spec(app, nil), do: app

  defp child_spec(app, args) do
    case Code.string_to_quoted(args) do
      {:ok, _quoted} -> "{#{app}, args: #{args}}"
      {:error, _} -> raise ArgumentError, "args must be Elixir source, got: #{inspect(args)}"
    end
  end

  ## Steps

  defp step(%{cmd: "eval", args: args}, index, name) do
    code = args["code"]

    case is_binary(code) and Code.string_to_quoted(code) do
      {:ok, _quoted} -> code
      _invalid -> raise ArgumentError, "#{name}: step #{index}: eval code isn't Elixir"
    end
  end

  defp step(%{cmd: cmd, args: args}, index, name) do
    case call(cmd, args) do
      {:looking, cmd} -> "# #{cmd} #{JSON.encode!(args)} only looks at the app; not replayed"
      quoted -> Macro.to_string(quoted)
    end
  rescue
    error in ArgumentError ->
      reraise ArgumentError,
              "#{name}: step #{index}: #{Exception.message(error)}",
              __STACKTRACE__
  end

  defp call("click", args),
    do: inspector(:click, [target(fetch(args, "target"))], given(args, ~w(option)) ++ opts(args))

  defp call(cmd, args) when cmd in @target_only,
    do: inspector(Map.fetch!(@functions, cmd), [target(fetch(args, "target"))], opts(args))

  defp call(cmd, args) when cmd in @no_target,
    do: inspector(Map.fetch!(@functions, cmd), [], opts(args))

  defp call("fill", %{"secret" => secret} = args)
       when is_binary(secret) and not is_map_key(args, "text"),
       do: inspector(:fill, [target(fetch(args, "target")), secret_env(secret)], opts(args))

  defp call("fill", args),
    do: inspector(:fill, [target(fetch(args, "target")), fetch(args, "text")], opts(args))

  defp call("select_option", args),
    do:
      inspector(
        :select_option,
        [target(fetch(args, "target")), fetch(args, "option")],
        opts(args)
      )

  defp call("press", %{"secret" => secret} = args)
       when is_binary(secret) and not is_map_key(args, "key") do
    target = if t = args["target"], do: [target: target(t)], else: []
    held = for key <- ~w(hold repeat held release), args[key] != nil, do: option(key, args[key])
    inspector(:press, [secret_env(secret)], target ++ held ++ opts(args))
  end

  defp call("press", args) do
    target = if t = args["target"], do: [target: target(t)], else: []

    # `release: false` is an option too: keep false, drop only what wasn't given.
    held = for key <- ~w(hold repeat held release), args[key] != nil, do: option(key, args[key])
    inspector(:press, [fetch(args, "key")], target ++ held ++ opts(args))
  end

  defp call("type", %{"secret" => secret} = args)
       when is_binary(secret) and not is_map_key(args, "text") do
    into = if t = args["into"], do: [into: target(t)], else: []
    inspector(:type, [secret_env(secret)], into ++ opts(args))
  end

  defp call("type", args) do
    into = if t = args["into"], do: [into: target(t)], else: []
    inspector(:type, [fetch(args, "text")], into ++ opts(args))
  end

  defp call("compose", %{"secret" => secret} = args)
       when is_binary(secret) and not is_map_key(args, "text") do
    inspector(
      :compose,
      [target(fetch(args, "target")), secret_env(secret)],
      given(args, ~w(commit cancel dead_keys selection)) ++ opts(args)
    )
  end

  defp call("compose", args),
    do:
      inspector(
        :compose,
        [target(fetch(args, "target")), args["text"]],
        given(args, ~w(commit cancel dead_keys selection)) ++ opts(args)
      )

  defp call("drag", args),
    do:
      inspector(
        :drag,
        [target(fetch(args, "from")), target(fetch(args, "to"))],
        given(args, ~w(steps)) ++ opts(args)
      )

  defp call("drop_files", args),
    do:
      inspector(
        :drop_files,
        [target(fetch(args, "target")), fetch(args, "paths")],
        given(args, ~w(steps cancel)) ++ opts(args)
      )

  defp call("scroll", args),
    do:
      inspector(
        :scroll,
        [target(fetch(args, "target")), {args["dx"] || 0, args["dy"] || 0}],
        opts(args)
      )

  defp call("pinch", args),
    do:
      inspector(
        :pinch,
        [target(fetch(args, "target")), fetch(args, "factor")],
        given(args, ~w(steps cancel)) ++ opts(args)
      )

  defp call("swipe", args),
    do:
      inspector(
        :swipe,
        [
          target(fetch(args, "target")),
          known(@directions, fetch(args, "direction"), "swipe direction")
        ],
        given(args, ~w(distance steps)) ++ opts(args)
      )

  defp call("long_press", args),
    do:
      inspector(
        :long_press,
        [target(fetch(args, "target"))],
        given(args, ~w(duration touch)) ++ opts(args)
      )

  defp call("touch", args) do
    by =
      case args["by"] do
        nil -> []
        [dx, dy] when is_number(dx) and is_number(dy) -> [by: {dx, dy}]
        other -> raise ArgumentError, "by must be [dx, dy] points, got: #{inspect(other)}"
      end

    inspector(
      :touch,
      [target(fetch(args, "target"))],
      by ++ given(args, ~w(steps hold)) ++ opts(args)
    )
  end

  defp call("resize", args),
    do: inspector(:resize, [{fetch(args, "width"), fetch(args, "height")}], opts(args))

  defp call("fullscreen", args),
    do: inspector(:fullscreen, [args["exit"] != true], opts(args))

  defp call("move_window", args) do
    to =
      case {args["x"], args["y"]} do
        {nil, nil} -> nil
        {x, y} when is_number(x) and is_number(y) -> {x, y}
        other -> raise ArgumentError, "move_window needs both x and y, got: #{inspect(other)}"
      end

    inspector(:move_window, [to], given(args, ~w(display)) ++ opts(args))
  end

  defp call("menu", args), do: inspector(:menu, [fetch(args, "path")], opts(args))

  defp call("file_chooser", args) do
    cond do
      args["clear"] == true -> inspector(:file_chooser, [:clear], [])
      args["cancel"] == true -> inspector(:file_chooser, [:cancel], [])
      is_list(args["paths"]) -> inspector(:file_chooser, [args["paths"]], [])
      true -> {:looking, "file_chooser"}
    end
  end

  defp call(cmd, %{"scale" => scale}) when cmd in ~w(ui_scale text_scale) and scale != nil,
    do: inspector(Map.fetch!(@functions, cmd), [scale(scale)], [])

  defp call("appearance", %{"mode" => mode}) when mode != nil,
    do: inspector(:appearance, [known(@modes, mode, "appearance mode")], [])

  defp call("clipboard", args) do
    cond do
      args["clear"] == true -> inspector(:clipboard, [:clear], [])
      is_binary(args["set"]) -> inspector(:clipboard, [{:set, args["set"]}], [])
      true -> {:looking, "clipboard"}
    end
  end

  # A display without an animation clock answers `{:error, :unsupported}`: the match fails.
  defp call("clock", args) do
    caret = if c = args["caret"], do: [caret: known(@carets, c, "clock caret")], else: []

    case clock_action(args) do
      :status -> {:looking, "clock"}
      action -> assert_match(quote(do: %{state: _}), inspector(:clock, [action], caret))
    end
  end

  defp call("announcements", %{"clear" => true} = args),
    do: inspector(:announcements, [], given(args, ~w(since clear)) ++ opts(args))

  defp call("perf", %{"mark" => mark} = args) when mark not in [nil, false],
    do: inspector(:perf, [], given(args, ~w(since mark slow_ms gc)) ++ opts(args))

  defp call("opened", %{"clear" => true}), do: inspector(:opened, [], clear: true)

  defp call("stub", args) do
    case GPUI.Stub.parse_command(args) do
      {:ok, :reset_all} ->
        inspector(:stub, [], reset: true)

      {:ok, {:reset, name}} ->
        inspector(:stub, [name], reset: true)

      {:ok, {:with, name, value}} ->
        inspector(:stub, [name], with: literal(value))

      {:ok, {:emit, name, event, emit_args}} ->
        extra = if args["args"], do: [args: literal(emit_args)], else: []
        inspector(:stub, [name], [{:emit, literal(event)} | extra])

      {:error, message} ->
        raise ArgumentError, message
    end
  end

  defp call("stubs", %{"clear" => true} = args),
    do: inspector(:stubs, [], given(args, ~w(name clear)))

  defp call("screenshot", args) do
    target = if t = args["target"], do: [target: target(t)], else: []
    inspector(:screenshot, [args["path"]], target ++ opts(args))
  end

  defp call("expect", args) do
    assertion =
      args
      |> Map.drop(["target" | @expect_option_keys])
      |> Enum.sort_by(&assertion_rank/1)
      |> Enum.map(fn {key, value} ->
        {known(@assertions, key, "assertion"), assertion_value(key, value)}
      end)

    target = if t = args["target"], do: target(t)

    opts =
      for key <- @expect_option_keys, args[key] not in [nil, false], do: option(key, args[key])

    args = if opts == [], do: [target, assertion], else: [target, assertion, opts]
    assert_match(quote(do: %{pass: true}), inspector(:expect, args, []))
  end

  defp call("wait_for", args) do
    gone = if args["gone"] == true, do: [gone: true], else: []
    inspector(:wait_for, [target(fetch(args, "query"))], gone ++ opts(args))
  end

  # A step a flow replays (it changes or checks the app) that has no call above would
  # otherwise be skipped by the test without a word: fail instead, naming the command.
  defp call(cmd, args) do
    if Flow.replayable?(cmd, args),
      do: raise(ArgumentError, "#{cmd} has no GPUI.Inspector call to replay it with"),
      else: {:looking, cmd}
  end

  defp clock_action(args) do
    case Enum.filter(~w(pause resume finish advance), &(args[&1] not in [nil, false])) do
      [] -> :status
      ["advance"] -> {:advance, args["advance"]}
      [action] -> Map.fetch!(@clock_actions, action)
      actions -> raise ArgumentError, "clock takes one action, got: #{Enum.join(actions, ", ")}"
    end
  end

  defp scale("system"), do: :system
  defp scale(scale), do: scale

  defp fetch(args, key) do
    case Map.fetch(args, key) do
      {:ok, value} when value != nil -> value
      _missing -> raise ArgumentError, "#{key} is required"
    end
  end

  defp given(args, keys),
    do: for(key <- keys, args[key] not in [nil, false], do: option(key, args[key]))

  # As the endpoint reads them: a false option is left out.
  defp opts(args),
    do: for(key <- @option_keys, args[key] not in [nil, false], do: option(key, args[key]))

  defp option(key, value), do: {Map.fetch!(@options, key), literal(value)}

  defp known(atoms, key, what) do
    case Map.fetch(atoms, key) do
      {:ok, atom} -> atom
      :error -> raise ArgumentError, "unknown #{what} #{inspect(key)}"
    end
  end

  ## Values

  # `GPUI.Inspector.function(runtime, args..., opts)`, the options left out when none.
  defp inspector(function, args, opts) do
    args = Enum.map(args, &literal/1) ++ if(opts == [], do: [], else: [opts])
    alias = {:__aliases__, [alias: false], [:Inspector]}
    {{:., [], [alias, function]}, [], [Macro.var(:runtime, nil) | args]}
  end

  defp assert_match(pattern, call), do: quote(do: assert(unquote(pattern) = unquote(call)))

  # A target as the same locator in Elixir: a string as it is, a point as a tuple, a
  # selector as a map in the locator's key order. An unknown selector key is kept as it
  # was, so the test fails the way the flow does.
  defp target([x, y]) when is_number(x) and is_number(y), do: {x, y}

  defp target(%{} = selector) do
    keys = Map.new(Locator.keys(), &{Atom.to_string(&1), &1})

    if Enum.all?(Map.keys(selector), &Map.has_key?(keys, &1)) do
      fields =
        for key <- Locator.keys(),
            Map.has_key?(selector, Atom.to_string(key)),
            value = selector[Atom.to_string(key)],
            do: {key, if(key == :within, do: target(value), else: literal(value))}

      {:%{}, [], fields}
    else
      Macro.escape(selector)
    end
  end

  defp target(other), do: other

  defp assertion_rank({key, _value}) do
    case Enum.find_index(@assertion_order, &(&1 == key)) do
      nil -> {1, key}
      rank -> {0, rank}
    end
  end

  # Limits read as options: atom keys. Masks are targets.
  defp assertion_value(key, %{} = limits) when key in ~w(perf a11y stub),
    do:
      {:%{}, [],
       Enum.map(limits, fn {k, v} ->
         {known(@limits[key], k, "#{key} option"), literal(v)}
       end)}

  defp assertion_value("mask", targets) when is_list(targets), do: Enum.map(targets, &target/1)
  defp assertion_value(_key, value), do: literal(value)

  # Values already quoted (selectors, tuples, keyword options) stay as they are; JSON
  # values are escaped.
  defp literal({:%{}, _, _} = quoted), do: quoted
  defp literal({a, b}) when is_atom(a) or is_number(a), do: {a, literal(b)}
  defp literal(value) when is_map(value), do: Macro.escape(value)
  defp literal(value) when is_list(value), do: Enum.map(value, &literal/1)

  # Written with underscores, as `mix format` users and Credo expect (`10_000`).
  defp literal(value) when is_integer(value) and value >= 10_000 do
    digits = value |> Integer.to_string() |> String.reverse() |> String.graphemes()
    token = digits |> Enum.chunk_every(3) |> Enum.map_join("_", &Enum.join/1) |> String.reverse()
    {:__block__, [token: token], [value]}
  end

  defp literal(value), do: value

  defp secret_env(name) do
    env_var = GPUI.Inspector.Flow.secret_env_var(name)
    {{:., [], [{:__aliases__, [alias: false], [:System]}, :fetch_env!]}, [], [env_var]}
  end
end
