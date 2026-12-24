defmodule Mix.Tasks.Gpui.Inspect do
  @shortdoc "Inspects and drives a running GPUI app (started with GPUI_INSPECT=1)"
  @moduledoc """
  Talks to a running GPUI application's inspector endpoint (`GPUI.Inspector.Server`):
  what is on screen and in what state, real clicks, typing, keys, drags and scrolls
  dispatched into its window whether or not it has focus (each waiting until its target
  can take it, and reporting what it changed), its menus and file dialogs, assertions
  that retry until they hold, and screenshots. Prints JSON.

  Start the application with `GPUI_INSPECT=1`, e.g. `GPUI_INSPECT=1 mix run --no-halt`.

  In an application project Mix compiles changed dependencies before it runs this task,
  a GPUI path dependency's native library included (minutes, with the build's output on
  stdout). This alias in the app's `mix.exs` runs the GPUI the app was last built with
  and compiles nothing (it builds the dependencies only where they never were built; see
  "From a terminal" in the inspector guide):

      aliases: ["gpui.inspect": &gpui_inspect/1]

      defp gpui_inspect(args) do
        Mix.Task.run("deps.loadpaths", ["--no-deps-check"])
        if !Code.ensure_loaded?(Mix.Tasks.Gpui.Inspect), do: Mix.Task.rerun("deps.loadpaths")
        Mix.Task.run("gpui.inspect", args)
      end

  Looking:

      mix gpui.inspect list                      # running inspectable apps
      mix gpui.inspect aria_snapshot [--within TARGET] [--format tree] [--json]
                                                 # the outline as text; --json: {"snapshot": ...}
      mix gpui.inspect find QUERY                # by id, label, name or text (or a selector;
                                                 # with "nth" only that match)
      mix gpui.inspect layout | tree [--all]     # every element with bounds and state
      mix gpui.inspect at X Y                    # what a press / drag / drop at a point reaches
      mix gpui.inspect windows | displays | dialogs | assigns | events [N]
      mix gpui.inspect screenshot PATH [--target TARGET]  # PNG of the window or an element

  Acting (each waits until TARGET is actionable, then returns the handled events and an
  `effect` verdict):

      mix gpui.inspect click TARGET [--modifiers shift,primary] [--button right]
      mix gpui.inspect click SELECT --option OPTION  # open a select and choose (label or value)
      mix gpui.inspect dblclick | hover | focus TARGET
      mix gpui.inspect fill TARGET TEXT          # replace an input's text
      mix gpui.inspect clear | check | uncheck TARGET
      mix gpui.inspect select_option TARGET OPTION
      mix gpui.inspect press KEY [--target TARGET] [--modifiers shift]  # enter, ctrl-s, primary-s
         [--hold MS | --repeat N]                # held down: the OS's auto-repeat
         [--no-release] [--held]                 # left down / still down from the last press
      mix gpui.inspect type TEXT [--into TARGET] # typed into the focused (or clicked) input
      mix gpui.inspect compose TARGET TEXT [--selection START,END]
                                                 # input method (IME): TEXT marked, being
                                                 # composed (again: updated)
      mix gpui.inspect compose TARGET [TEXT] --commit  # TEXT (or the marked text) put in
                                                 # its place, ending the composition
      mix gpui.inspect compose TARGET --cancel   # the marked text removed
      mix gpui.inspect compose TARGET "´e" --dead-keys  # accents are dead keys: é
      mix gpui.inspect drag FROM TO [--steps 12] # reports where it dropped, or why not
      mix gpui.inspect drop_files TARGET PATH... [--steps 12] [--cancel]
                                                 # files dragged in from outside the app
      mix gpui.inspect scroll TARGET DY [DX] [--modifiers primary]
                                                 # positive DY scrolls down; with primary
                                                 # a pan/zoom viewport zooms instead
      mix gpui.inspect pinch TARGET FACTOR [--steps 1] [--cancel]
                                                 # trackpad pinch: 2 zooms in twice as large
      mix gpui.inspect swipe TARGET left|right|up|down [--distance 200] [--steps 5]
                                                 # two fingers on a trackpad; the content
                                                 # follows them (left pages to the right)
      mix gpui.inspect long_press TARGET [--duration 800] [--touch]
                                                 # press, hold, release
      mix gpui.inspect touch TARGET [--by DX,DY] [--hold MS] [--steps 10]
                                                 # a finger: a tap, or with --by a pan
      mix gpui.inspect scroll_to TARGET
      mix gpui.inspect move|down|up TARGET [--button left]  # low level, no waiting
      mix gpui.inspect blur | activate | close
      mix gpui.inspect resize WIDTH HEIGHT

  The window's state (each waits until the window system reports it, then prints the
  window's state; headless windows simulate it):

      mix gpui.inspect minimize | restore | maximize | unmaximize
      mix gpui.inspect fullscreen [--exit]
      mix gpui.inspect move_window X Y [--display ID]  # top-left to screen points (with
                                                 # --display, from that display's corner)
      mix gpui.inspect move_window --display ID  # centred on another display

  Menus and file dialogs (queue the answer before the action that opens the dialog), and
  what the app opened with the system (a headless app opens nothing on the screen):

      mix gpui.inspect menus
      mix gpui.inspect menu File Save
      mix gpui.inspect file_chooser [PATH...] [--cancel | --clear]  # queue an answer,
                                                 # drop unused ones, or list them
      mix gpui.inspect opened [--clear]          # URLs and paths it opened or revealed
      mix gpui.inspect stubs [NAME] [--clear]    # registered dependency stubs and calls
      mix gpui.inspect stub NAME with VALUE      # enable a fake (scenario name or JSON)
      mix gpui.inspect stub NAME emit EVENT [JSON]  # make an active fake emit to its sink
      mix gpui.inspect stub [NAME] reset         # switch one or all fakes off

  Asserting, waiting and the application:

      mix gpui.inspect expect TARGET text Saved [--exact]  # also value, visible, hidden,
                                                 # enabled, disabled, checked, focused,
                                                 # selected, expanded, count,
                                                 # interaction (e.g. hover, focus-visible)
                                                 # (text matches a part, case-insensitive:
                                                 # pass --exact for the whole text)
      mix gpui.inspect expect assigns PATH VALUE # e.g. expect assigns user.name '"Ada"'
      mix gpui.inspect expect screenshot NAME [--target TARGET] [--mask TARGET]...
                                                 # the window looks like its baseline
                                                 # test/screenshots/NAME-<platform>.png
                                                 # (NAME-<platform>@2x.png at scale 2)
         [--max-diff-pixels N] [--max-diff-pixel-ratio R] [--threshold 0.2]
         [--animations allow] [--caret initial] [--update] [--dir DIR]
      mix gpui.inspect expect tab_order ID_OR_NAME,...  # Tab visits exactly these, in order
      mix gpui.inspect expect a11y MAX           # at most MAX audit findings, or a JSON
                                                 # object {"max", "rules", "exclude", ...}
      mix gpui.inspect expect announced TEXT [--since MARK] [--exact]
      mix gpui.inspect expect perf '{"max_frame_ms": 50, "memory_growth_mb": 20}'
                                                 # frame times and memory growth since a
                                                 # perf mark ("since": NAME) within limits
      mix gpui.inspect expect stub NAME CALLED [TIMES]
                                                 # stub received CALLED (optionally TIMES times)
      mix gpui.inspect clock [pause | resume | finish | advance MS] [--caret initial]
                                                 # animation time; none: its state
      mix gpui.inspect perf [SINCE] [--mark NAME] [--slow-ms MS] [--gc]
                                                 # frames per window (avg/p95/max ms, slow)
                                                 # and memory since a mark; --mark takes one
                                                 # (memory then after GC, as the mark's)
      mix gpui.inspect coverage start [NAME] [--cover]  # count what is rendered and handled
      mix gpui.inspect coverage [NAME] [--out FILE]     # bound phx-* events vs handled per
      mix gpui.inspect coverage stop [NAME] [--out FILE]  # view, elements never acted on,
                                                 # views never rendered (--cover: :cover lines)
      mix gpui.inspect settle                    # until quiet and drawn
      mix gpui.inspect wait_for QUERY [--gone]
      mix gpui.inspect mark                      # then: logs --since MARK [--level warning]
      mix gpui.inspect logs [--since N] [--level LEVEL]
      mix gpui.inspect health | attest | capabilities | specs
      mix gpui.inspect reload                    # recompile edited code into the running app
      mix gpui.inspect eval 'CODE' [--timeout MS]
                                                 # Elixir in the app; `runtime` is bound;
                                                 # stopped after MS (no limit without it)

  The app's environment (each without an argument reads it):

      mix gpui.inspect ui_scale [SCALE | system] # the app's UI scale, or follow the system's
      mix gpui.inspect text_scale [SCALE | system]  # simulate the system's text size
                                                 # setting (system: the real one again)
      mix gpui.inspect appearance [light | dark | system]  # the windows' appearance,
                                                 # without the OS setting
      mix gpui.inspect display_scale [SCALE | system]  # simulate the displays' scale
                                                 # factor (DPI / 96), as on another display
      mix gpui.inspect clipboard [get | set TEXT | clear]

  Accessibility (`GPUI.Inspector.A11y`, `GPUI.Inspector.Announcements`,
  `GPUI.Inspector.OSA11y`):

      mix gpui.inspect a11y_audit [--rules R,...] [--exclude R,...] [--within TARGET]
                                                 # [--no-pixels]: findings with their fix
      mix gpui.inspect tab_order [--max N] [--no-reverse]  # Tab/Shift+Tab order, traps
      mix gpui.inspect announcements [--since MARK] [--clear]  # what live regions said
      mix gpui.inspect os_a11y [--format tree]   # the OS accessibility tree (UI Automation
                                                 # on Windows, NSAccessibility on macOS,
                                                 # AT-SPI on Linux) against aria_snapshot

  Recording and replaying (`GPUI.Inspector.Trace`, `GPUI.Inspector.Flow`):

      mix gpui.inspect trace_start [DIR] [--name NAME] [--no-screenshots] [--video [--fps 10]]
                                                 # [--keep-eval]: evals stay in flow.json;
                                                 # [--stable-targets]: generated-looking ids
                                                 # become role and name in flow.json;
                                                 # --video: DIR/video.png, an animated PNG
                                                 # [--cover]: :cover lines in coverage.json
      mix gpui.inspect trace_stop                # writes DIR/index.html, DIR/flow.json and
                                                 # DIR/coverage.json; its notes: evals left
                                                 # out, generated ids
      mix gpui.inspect record_start [FLOW.json] [--name NAME] [--window ID] [--stable-targets]
                                                 # a person's clicks and typing become a
      mix gpui.inspect record_stop               # flow, written as it grows (needs a
                                                 # visible window; or `mix gpui.record`)
      mix gpui.inspect run_flow FLOW.json [--trace DIR] [--no-health] [--update-screenshots]
         [--step-timeout MS] [--secret FIELD | FIELD=VALUE] # FIELD reads GPUI_SECRET_<FIELD>
                                                 # (FIELD=VALUE is visible in the process list)

  Every command between `trace_start` and `trace_stop` is a step of the trace; open its
  `index.html` to see them with screenshots, and keep its `flow.json` as a smoke test
  (`mix gpui.smoke` in `gpui_dev` runs a directory of them).

  `expect screenshot` (`GPUI.Inspector.Screenshot`) waits until the window stops
  changing, finishes animations and hides the caret, and compares it with the baseline in
  the app's `test/screenshots/` (`--dir` or `GPUI_SCREENSHOTS_DIR` elsewhere), one per
  platform. A missing baseline is written from the capture and the assertion fails:
  check the image, run again. `--update` (or `GPUI_UPDATE_SCREENSHOTS=1` in the app's
  environment) rewrites a baseline that doesn't match. A mismatch writes NAME-expected,
  -actual and -diff PNGs to the trace step, else the app's `_build/gpui_screenshots/`.

  A TARGET is an element id or `'#id'` (as `aria_snapshot` writes it; quote the `#`),
  an accessibility label, a text run's text, `X,Y` in window
  points, or a selector as JSON: `'{"role": "button", "name": "Save"}'` (keys `role`,
  `name`, `text`, `label`, `test_id`, `tag`, `has_text`, `within`, `nth`, `exact`,
  `position` (`[x, y]` from the element's top-left where the action lands); text
  written `/pattern/flags` is a regex). Options: `--window ID`, `--timeout MS` (default
  5000), `--force` (skip the actionability checks); `--app NAME`, `--pid OS_PID` or
  `--file ENDPOINT_FILE` to pick among several running apps (the most recently started
  one otherwise). When that pid, or the app that wrote that file, has exited (an app that
  allows one instance hands off to its running copy and exits), it fails saying so and
  naming the running copies' endpoints and pids instead of driving one of them; when a
  newer endpoint was left by an app that exited, a note on stderr says which one it
  drives instead.

  Output is JSON (floats written out, `2000.0`), except `aria_snapshot`, which prints its
  outline as text (`--json` for the JSON object, `{"snapshot": "..."}`).
  """

  use Mix.Task

  alias GPUI.Inspector.Client

  @switches [
    window: :integer,
    app: :string,
    pid: :string,
    file: :string,
    all: :boolean,
    steps: :integer,
    hold: :integer,
    repeat: :integer,
    held: :boolean,
    release: :boolean,
    modifiers: :string,
    button: :string,
    option: :string,
    into: :string,
    target: :string,
    within: :string,
    format: :string,
    gone: :boolean,
    cancel: :boolean,
    commit: :boolean,
    dead_keys: :boolean,
    selection: :string,
    clear: :boolean,
    exact: :boolean,
    force: :boolean,
    timeout: :integer,
    step_timeout: :integer,
    since: :integer,
    level: :string,
    name: :string,
    screenshots: :boolean,
    trace: :string,
    health: :boolean,
    mask: :keep,
    max_diff_pixels: :integer,
    max_diff_pixel_ratio: :float,
    threshold: :float,
    animations: :string,
    caret: :string,
    update: :boolean,
    dir: :string,
    update_screenshots: :boolean,
    rules: :string,
    exclude: :string,
    pixels: :boolean,
    reverse: :boolean,
    max: :integer,
    mark: :string,
    slow_ms: :float,
    gc: :boolean,
    video: :boolean,
    fps: :integer,
    json: :boolean,
    keep_eval: :boolean,
    stable_targets: :boolean,
    cover: :boolean,
    out: :string,
    distance: :float,
    duration: :integer,
    touch: :boolean,
    by: :string,
    display: :integer,
    exit: :boolean,
    with: :string,
    emit: :string,
    args: :string,
    reset: :boolean,
    secret: :keep
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, args, _invalid} = OptionParser.parse(argv, strict: @switches)

    case args do
      ["list"] -> print(Enum.map(Client.endpoints(), &Map.drop(&1, ["token"])))
      [] -> Mix.shell().info(@moduledoc)
      [cmd | rest] -> print(request(endpoint!(opts), cmd, args(cmd, rest, opts)), cmd, opts)
    end
  end

  @actions ~w(click dblclick hover focus clear check uncheck scroll_to)

  defp args(cmd, rest, opts) do
    cmd
    |> command_args(rest, opts)
    |> Map.merge(%{timeout: opts[:timeout], force: opts[:force], exact: opts[:exact]})
  end

  defp command_args("tree", [], opts), do: %{all: opts[:all] == true}
  defp command_args("find", [query], _opts), do: %{query: target(query)}
  defp command_args("at", [x, y], _opts), do: %{x: number(x), y: number(y)}

  defp command_args("aria_snapshot", [], opts),
    do: %{within: opts[:within] && target(opts[:within]), format: opts[:format]}

  defp command_args("screenshot", [path], opts),
    do: %{path: Path.expand(path), target: opts[:target] && target(opts[:target])}

  defp command_args("click", [target], opts),
    do: Map.merge(press(opts), %{target: target(target), option: opts[:option]})

  defp command_args(action, [target], opts) when action in @actions,
    do: Map.put(press(opts), :target, target(target))

  defp command_args("fill", [target, text], _opts), do: %{target: target(target), text: text}

  defp command_args("select_option", [target, option], _opts),
    do: %{target: target(target), option: option}

  defp command_args("press", [key], opts),
    do: %{
      key: key,
      target: opts[:target] && target(opts[:target]),
      modifiers: press(opts).modifiers,
      hold: opts[:hold],
      repeat: opts[:repeat],
      held: opts[:held],
      release: opts[:release]
    }

  defp command_args("drag", [from, to], opts),
    do: %{from: target(from), to: target(to), steps: opts[:steps]}

  # Paths relative to this shell's directory, not the app's.
  defp command_args("drop_files", [target | [_ | _] = paths], opts),
    do: %{
      target: target(target),
      paths: Enum.map(paths, &Path.expand/1),
      steps: opts[:steps],
      cancel: opts[:cancel]
    }

  defp command_args(pointer, [target], opts) when pointer in ~w(move down up),
    do: Map.put(press(opts), :target, target(target))

  defp command_args("scroll", [target, dy | dx], opts),
    do: %{
      target: target(target),
      dy: number(dy),
      dx: number(List.first(dx) || "0"),
      modifiers: press(opts).modifiers
    }

  defp command_args("pinch", [target, factor], opts),
    do: %{
      target: target(target),
      factor: number(factor),
      steps: opts[:steps],
      cancel: opts[:cancel]
    }

  defp command_args("swipe", [target, direction], opts),
    do: %{
      target: target(target),
      direction: direction,
      distance: opts[:distance],
      steps: opts[:steps]
    }

  defp command_args("long_press", [target], opts),
    do: %{target: target(target), duration: opts[:duration], touch: opts[:touch]}

  defp command_args("touch", [target], opts),
    do: %{
      target: target(target),
      by: opts[:by] && opts[:by] |> String.split(",") |> Enum.map(&number/1),
      hold: opts[:hold],
      steps: opts[:steps]
    }

  defp command_args(cmd, [], _opts) when cmd in ~w(minimize restore maximize unmaximize),
    do: %{}

  defp command_args("fullscreen", [], opts), do: %{exit: opts[:exit] == true}

  defp command_args("move_window", [], opts), do: %{display: opts[:display]}

  defp command_args("move_window", [x, y], opts),
    do: %{x: number(x), y: number(y), display: opts[:display]}

  defp command_args("type", [text], opts),
    do: %{text: text, into: opts[:into] && target(opts[:into])}

  defp command_args("compose", [target | text], opts) when length(text) <= 1,
    do: %{
      target: target(target),
      text: List.first(text),
      commit: opts[:commit],
      cancel: opts[:cancel],
      dead_keys: opts[:dead_keys],
      selection: opts[:selection] && selection(opts[:selection])
    }

  defp command_args("resize", [width, height], _opts),
    do: %{width: number(width), height: number(height)}

  defp command_args("menu", [_menu, _item] = path, _opts), do: %{path: path}

  defp command_args("file_chooser", paths, opts) do
    cond do
      opts[:clear] -> %{clear: true}
      opts[:cancel] -> %{cancel: true}
      paths == [] -> %{}
      true -> %{paths: Enum.map(paths, &Path.expand/1)}
    end
  end

  defp command_args("opened", [], opts), do: %{clear: opts[:clear] == true}

  defp command_args("stubs", [], opts), do: %{clear: opts[:clear] == true}
  defp command_args("stubs", [name], opts), do: %{name: name, clear: opts[:clear] == true}

  defp command_args("stub", ["reset"], _opts), do: %{reset: true}
  defp command_args("stub", [], opts), do: stub_flag_args(nil, opts)
  defp command_args("stub", [name], opts), do: stub_flag_args(name, opts)
  defp command_args("stub", [name, "reset"], _opts), do: %{name: name, reset: true}

  defp command_args("stub", [name, "with", value], _opts),
    do: %{name: name, with: json_value(value)}

  defp command_args("stub", [name, "emit", event], _opts), do: %{name: name, emit: event}

  defp command_args("stub", [name, "emit", event, args_json], _opts),
    do: %{name: name, emit: event, args: json_object!(args_json, "stub emit args")}

  defp command_args(cmd, [], _opts) when cmd in ~w(ui_scale text_scale display_scale), do: %{}

  defp command_args(cmd, ["system"], _opts) when cmd in ~w(ui_scale text_scale display_scale),
    do: %{scale: "system"}

  defp command_args(cmd, [scale], _opts) when cmd in ~w(ui_scale text_scale display_scale),
    do: %{scale: number(scale)}

  defp command_args("appearance", [], _opts), do: %{}

  defp command_args("appearance", [mode], _opts) when mode in ~w(light dark system),
    do: %{mode: mode}

  defp command_args("clipboard", args, _opts) when args in [[], ["get"]], do: %{}
  defp command_args("clipboard", ["set", text], _opts), do: %{set: text}
  defp command_args("clipboard", ["clear"], _opts), do: %{clear: true}

  defp command_args("clock", [], opts), do: %{caret: opts[:caret]}

  defp command_args("clock", [action], opts) when action in ~w(pause resume finish),
    do: %{action => true, "caret" => opts[:caret]}

  defp command_args("clock", ["advance", ms], opts) do
    case Integer.parse(ms) do
      {ms, ""} when ms >= 0 -> %{advance: ms, caret: opts[:caret]}
      _ -> Mix.raise("clock advance takes whole milliseconds, got: #{ms}")
    end
  end

  defp command_args("expect", ["assigns", path, value], _opts),
    do: %{assigns: String.split(path, "."), equals: json_value(value)}

  defp command_args("expect", ["tab_order", stops], _opts),
    do: %{tab_order: String.split(stops, ",", trim: true)}

  defp command_args("expect", ["a11y", limit], _opts) do
    case json_value(limit) do
      max when is_integer(max) -> %{a11y: %{max: max}}
      %{} = options -> %{a11y: options}
      _other -> Mix.raise("expect a11y takes a number or a JSON object, got: #{limit}")
    end
  end

  defp command_args("expect", ["perf", limits], _opts) do
    case json_value(limits) do
      %{} = limits -> %{perf: limits}
      _other -> Mix.raise("expect perf takes a JSON object of limits, got: #{limits}")
    end
  end

  defp command_args("expect", ["stub", spec], _opts),
    do: %{stub: json_object!(spec, "expect stub")}

  defp command_args("expect", ["stub", name, called], _opts),
    do: %{stub: %{name: name, called: called}}

  defp command_args("expect", ["stub", name, called, times], _opts) do
    case Integer.parse(times) do
      {n, ""} when n >= 0 -> %{stub: %{name: name, called: called, times: n}}
      _ -> Mix.raise("expect stub times must be a non-negative integer, got: #{times}")
    end
  end

  defp command_args("expect", ["announced", text], opts),
    do: %{announced: text, since: opts[:since]}

  defp command_args("expect", [target, kind], _opts)
       when kind in ~w(visible hidden enabled disabled checked focused selected expanded),
       do: %{:target => target(target), kind => true}

  defp command_args("expect", ["screenshot", name], opts),
    do: %{
      screenshot: name,
      target: opts[:target] && target(opts[:target]),
      mask: opts |> Keyword.get_values(:mask) |> Enum.map(&target/1),
      max_diff_pixels: opts[:max_diff_pixels],
      max_diff_pixel_ratio: opts[:max_diff_pixel_ratio],
      threshold: opts[:threshold],
      animations: opts[:animations],
      caret: opts[:caret],
      update: opts[:update],
      dir: opts[:dir] && Path.expand(opts[:dir])
    }

  defp command_args("expect", [target, kind, value], _opts),
    do: %{:target => target(target), kind => json_value(value)}

  defp command_args("wait_for", [query], opts),
    do: %{query: target(query), gone: opts[:gone] == true}

  defp command_args("a11y_audit", [], opts),
    do: %{
      rules: opts[:rules] && String.split(opts[:rules], ",", trim: true),
      exclude: opts[:exclude] && String.split(opts[:exclude], ",", trim: true),
      within: opts[:within] && target(opts[:within]),
      pixels: opts[:pixels]
    }

  defp command_args("tab_order", [], opts), do: %{max: opts[:max], reverse: opts[:reverse]}
  defp command_args("os_a11y", [], opts), do: %{format: opts[:format]}

  defp command_args("announcements", [], opts),
    do: %{since: opts[:since], clear: opts[:clear]}

  defp command_args("events", [], _opts), do: %{}
  defp command_args("events", [n], _opts), do: %{limit: String.to_integer(n)}
  defp command_args("logs", [], opts), do: %{since: opts[:since], level: opts[:level]}
  defp command_args("eval", [code], _opts), do: %{code: code}

  defp command_args("perf", since, opts) when length(since) <= 1,
    do: %{since: List.first(since), mark: opts[:mark], slow_ms: opts[:slow_ms], gc: opts[:gc]}

  defp command_args("coverage", ["start"], opts), do: %{start: true, cover: opts[:cover]}
  defp command_args("coverage", ["start", name], opts), do: %{start: name, cover: opts[:cover]}
  defp command_args("coverage", ["stop"], opts), do: %{stop: true, path: out(opts)}
  defp command_args("coverage", ["stop", name], opts), do: %{stop: name, path: out(opts)}
  defp command_args("coverage", [], opts), do: %{path: out(opts)}
  defp command_args("coverage", [name], opts), do: %{since: name, path: out(opts)}

  defp command_args("trace_start", [], opts),
    do: %{
      name: opts[:name],
      screenshots: opts[:screenshots],
      video: opts[:video],
      fps: opts[:fps],
      keep_eval: opts[:keep_eval],
      stable_targets: opts[:stable_targets],
      cover: opts[:cover]
    }

  defp command_args("trace_start", [dir], opts),
    do: Map.put(command_args("trace_start", [], opts), :path, Path.expand(dir))

  defp command_args("trace_stop", [], _opts), do: %{}

  defp command_args("record_start", [], opts),
    do: %{name: opts[:name], stable_targets: opts[:stable_targets]}

  defp command_args("record_start", [path], opts),
    do: Map.put(command_args("record_start", [], opts), :path, Path.expand(path))

  defp command_args("record_stop", [], _opts), do: %{}

  defp command_args("run_flow", [path], opts),
    do: %{
      path: Path.expand(path),
      trace: opts[:trace] && Path.expand(opts[:trace]),
      health: opts[:health],
      update_screenshots: opts[:update_screenshots],
      step_timeout: opts[:step_timeout],
      secrets: secret_pairs!(Keyword.get_values(opts, :secret))
    }

  defp command_args(cmd, [], _opts)
       when cmd in ~w(windows displays layout assigns dialogs settle mark health attest
                      reload capabilities specs blur activate close menus),
       do: %{}

  defp command_args(cmd, args, _opts),
    do:
      Mix.raise(
        "unexpected arguments for #{cmd}: #{Enum.join(args, " ")} (mix help gpui.inspect)"
      )

  defp out(opts), do: opts[:out] && Path.expand(opts[:out])

  defp secret_pairs!([]), do: nil

  defp secret_pairs!(entries) do
    Map.new(entries, &GPUI.Inspector.Flow.parse_secret_option!/1)
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  defp press(opts) do
    %{
      modifiers: if(opts[:modifiers], do: String.split(opts[:modifiers], ",")),
      button: opts[:button]
    }
  end

  # `X,Y` is a point, `{...}` a JSON selector; anything else an id, label or text.
  defp target("{" <> _ = json) do
    case JSON.decode(json) do
      {:ok, %{} = selector} -> selector
      _ -> Mix.raise("not a JSON selector: #{json}")
    end
  end

  defp target(text) do
    with [x, y] <- String.split(text, ","),
         {{x, ""}, {y, ""}} <- {Float.parse(x), Float.parse(y)} do
      [x, y]
    else
      _ -> text
    end
  end

  # A JSON value when it reads as one (true, 3, "text", [..]); else the text itself.
  defp json_value(text) do
    case JSON.decode(text) do
      {:ok, value} -> value
      {:error, _} -> text
    end
  end

  defp json_object!(text, what) do
    case JSON.decode(text) do
      {:ok, %{} = map} -> map
      _ -> Mix.raise("#{what} must be a JSON object, got: #{text}")
    end
  end

  defp stub_flag_args(name, opts) do
    cond do
      opts[:reset] ->
        if(name, do: %{name: name, reset: true}, else: %{reset: true})

      name && opts[:with] != nil ->
        %{name: name, with: json_value(opts[:with])}

      name && opts[:emit] != nil ->
        args = if opts[:args], do: json_object!(opts[:args], "stub --args")
        %{name: name, emit: opts[:emit], args: args}

      true ->
        Mix.raise(
          "stub requires NAME with VALUE, NAME emit EVENT [JSON], NAME reset, or reset " <>
            "(mix help gpui.inspect)"
        )
    end
  end

  defp number(text) do
    case Float.parse(text) do
      {value, ""} -> value
      _ -> Mix.raise("not a number: #{text}")
    end
  end

  # `START,END`: grapheme offsets.
  defp selection(text) do
    with [first, last] <- String.split(text, ","),
         {first, ""} <- Integer.parse(first),
         {last, ""} <- Integer.parse(last) do
      [first, last]
    else
      _ -> Mix.raise("not a selection START,END: #{text}")
    end
  end

  defp request(endpoint, cmd, args) do
    args = if endpoint["window"], do: Map.put(args, :window, endpoint["window"]), else: args
    args = Map.reject(args, fn {_key, value} -> is_nil(value) end)

    case Client.request(endpoint, cmd, args) do
      {:ok, result} -> result
      {:error, error} -> Mix.raise(error)
    end
  end

  defp endpoint!(opts) do
    case Client.endpoint(Keyword.take(opts, [:app, :pid, :file])) do
      {:ok, endpoint} ->
        if notice = endpoint["notice"], do: Mix.shell().error("note: #{notice}")
        Map.put(endpoint, "window", opts[:window])

      {:error, reason} ->
        Mix.raise("#{reason} (mix help gpui.inspect)")
    end
  end

  # An outline is text to read: printed as it is, not as one escaped JSON string.
  defp print(%{"snapshot" => snapshot} = result, "aria_snapshot", opts)
       when map_size(result) == 1 and is_binary(snapshot) do
    if opts[:json], do: print(result), else: Mix.shell().info(String.trim_trailing(snapshot))
  end

  defp print(result, _cmd, _opts), do: print(result)

  defp print(value), do: Mix.shell().info(GPUI.Inspector.Server.encode!(value) |> pretty())

  defp pretty(json) do
    if Code.ensure_loaded?(:json) and function_exported?(:json, :format, 2),
      do: json |> :json.decode() |> :json.format(&format_value/3) |> IO.iodata_to_binary(),
      else: json
  end

  defp format_value(float, _encoder, _state) when is_float(float),
    do: GPUI.Inspector.Server.float_json(float)

  defp format_value(value, encoder, state), do: :json.format_value(value, encoder, state)
end
