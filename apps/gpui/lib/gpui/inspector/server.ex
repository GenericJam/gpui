defmodule GPUI.Inspector.Server do
  @moduledoc """
  A local endpoint that lets tools outside the running application (an agent, a shell,
  `mix gpui.inspect`) use `GPUI.Inspector` on it.

  Started with each `GPUI.Runtime` when the application runs with `GPUI_INSPECT=1` (or
  `config :gpui, inspect: true`); never otherwise. It listens on 127.0.0.1 on a free
  port and writes `<user cache>/gpui/inspect/<os pid>-<n>.json` (owner-only) with the
  `port`, a random `token`, the `app`, `os_pid` and `cwd`; the file is removed when the
  runtime stops.

  The protocol is one JSON object per line each way:

      {"token": "...", "cmd": "drag", "args": {"from": "grip-1", "to": "row-2"}}
      {"ok": true, "result": {...}}            or  {"ok": false, "error": "..."}

  `specs/0` (also the `specs` command) describes every command with a JSON-Schema of its
  arguments, written for an agent; `commands/0` lists their names. Window commands take
  `window`; a target is an element id, an accessibility label, a text run's text,
  `[x, y]`, or a selector object (`GPUI.Inspector.Locator`):

    * looking: `aria_snapshot`, `find`, `layout`, `tree`, `at`, `windows`, `dialogs`,
      `assigns`, `events`, `screenshot` (without a `path` the reply carries the PNG
      base64-encoded);
    * acting (waiting until the target is actionable): `click`, `dblclick`, `hover`,
      `fill`, `clear`, `check`, `uncheck`, `select_option`, `press`, `type`, `compose`
      (input method composition), `focus`, `blur`, `drag`, `drop_files`, `scroll`,
      `pinch`, `swipe`, `long_press`, `touch`, `scroll_to`, and low-level `move` /
      `down` / `up`;
    * the window and the OS-drawn UI: `resize`, `activate`, `close`, `minimize`,
      `restore`, `maximize`, `unmaximize`, `fullscreen`, `move_window`, `displays`,
      `menus`, `menu`, `file_chooser`, `opened`;
    * dependency stubs (`GPUI.Stub`): `stub` (enable, emit, reset) and `stubs` (list
      registered stubs and recorded calls);
    * asserting and waiting: `expect`, `settle`, `wait_for`;
    * accessibility: `tab_order`, `a11y_audit`, `announcements` (live regions are
      recorded from the endpoint's start, `GPUI.Inspector.Announcements`), `os_a11y`
      (the operating system's accessibility tree against `aria_snapshot`);
    * animation time: `clock` (pause, advance, finish or resume animations);
    * the app's environment: `ui_scale`, `text_scale` (simulates the system's text size
      setting), `display_scale` (simulates the displays' scale factor, DPI),
      `appearance` (light or dark, without the OS setting) and `clipboard`;
    * performance: `perf` (frame times per window and memory since a mark);
    * coverage: `coverage` (the `phx-*` events the rendered views bound and those
      handled, elements never acted on and views never rendered since a start,
      `GPUI.Inspector.Coverage`);
    * the application: `logs`, `mark`, `health`, `attest`, `reload`, `eval`,
      `capabilities`, `specs`;
    * recording and replaying: `trace_start` / `trace_stop` record every command the
      endpoint handles in between as a trace (`GPUI.Inspector.Trace`) and write a viewer
      and a replayable flow; `record_start` / `record_stop` turn what a person does with
      the real mouse and keyboard into a flow (`GPUI.Inspector.Recorder`); `run_flow`
      replays one (`GPUI.Inspector.Flow`).

  A request may carry `"trace": false` to stay out of a trace being recorded (a
  dashboard polling the app, say).

  The endpoint also keeps a buffer of recent `Logger` messages (`GPUI.Inspector.Log`).
  """

  use GenServer
  require Logger

  alias GPUI.Inspector
  alias GPUI.Inspector.{Coverage, Diagnostics, Flow, Trace}

  @doc "Starts an endpoint for `runtime` when inspection is turned on; otherwise nothing."
  @spec maybe_start(pid(), module()) :: :ok
  def maybe_start(runtime, app) do
    if enabled?() do
      case GenServer.start(__MODULE__, runtime: runtime, app: app) do
        {:ok, _pid} -> :ok
        {:error, reason} -> Logger.warning("GPUI inspector not started: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc "Whether `GPUI_INSPECT=1` or `config :gpui, inspect: true` turns inspection on."
  @spec enabled?() :: boolean()
  def enabled?,
    do: System.get_env("GPUI_INSPECT") == "1" or Application.get_env(:gpui, :inspect, false)

  @doc "Where endpoint files are written."
  @spec directory() :: Path.t()
  def directory, do: Path.join(:filename.basedir(:user_cache, "gpui"), "inspect")

  @impl GenServer
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)
    Process.flag(:trap_exit, true)
    runtime_ref = Process.monitor(runtime)

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)
    token = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    app = Keyword.fetch!(opts, :app)
    file = write_endpoint(port, token, app)
    server = self()
    acceptor = spawn_link(fn -> accept(socket, runtime, token, server) end)
    GPUI.Inspector.Log.install()
    _recorder = GPUI.Inspector.Announcements.ensure_started(runtime)
    Logger.info("GPUI inspector listening on 127.0.0.1:#{port} (#{file})")

    {:ok,
     %{
       socket: socket,
       file: file,
       acceptor: acceptor,
       runtime: runtime,
       runtime_ref: runtime_ref,
       app: inspect(app),
       trace: nil,
       recording: nil
     }}
  end

  @impl GenServer
  def handle_call(:trace, _from, state), do: {:reply, state.trace && elem(state.trace, 0), state}

  def handle_call({:trace_start, _args}, _from, %{trace: {trace, _ref}} = state) do
    error = "a trace is already recording to #{Trace.dir(trace)}; trace_stop it first"
    {:reply, {:error, error}, state}
  end

  def handle_call({:trace_start, args}, _from, state) do
    opts =
      [
        path: args["path"],
        screenshots: args["screenshots"] != false,
        app: state.app,
        cover: args["cover"] == true
      ]
      |> Keyword.merge(if args["name"], do: [name: args["name"]], else: [])
      |> Keyword.merge(if args["video"] == true, do: [video: video_opts(args)], else: [])
      |> Keyword.merge(if args["keep_eval"] == true, do: [keep_eval: true], else: [])
      |> Keyword.merge(if args["stable_targets"] == true, do: [stable_targets: true], else: [])

    case Trace.start(state.runtime, opts) do
      {:ok, trace} ->
        ref = Process.monitor(trace)
        reply = %{dir: Trace.dir(trace), screenshots: opts[:screenshots], video: !!opts[:video]}
        {:reply, {:ok, reply}, %{state | trace: {trace, ref}}}

      {:error, message} ->
        {:reply, {:error, message}, state}
    end
  end

  def handle_call({:record_start, _args}, _from, %{recording: {_recorder, _ref}} = state),
    do: {:reply, {:error, "a recording is running; record_stop it first"}, state}

  # Until the stopped recorder is gone it may still turn input observation off.
  def handle_call({:record_start, _args}, _from, %{recording: {:stopping, _, _}} = state),
    do: {:reply, {:error, "the last recording is still stopping; try again"}, state}

  def handle_call({:record_start, args}, _from, state) do
    opts =
      for {key, arg} <- [
            path: "path",
            name: "name",
            window: "window",
            stable_targets: "stable_targets"
          ],
          args[arg],
          do: {key, args[arg]}

    case GPUI.Inspector.record_start(state.runtime, opts) do
      {:ok, recorder} ->
        reply = %{recording: true, path: opts[:path] && Path.expand(opts[:path])}
        {:reply, {:ok, reply}, %{state | recording: {recorder, Process.monitor(recorder)}}}

      {:error, message} ->
        {:reply, {:error, message}, state}
    end
  end

  def handle_call(:record_stop, from, %{recording: {recorder, ref}} = state)
      when is_pid(recorder) do
    spawn(fn -> GenServer.reply(from, stop_recording(recorder)) end)
    {:noreply, %{state | recording: {:stopping, recorder, ref}}}
  end

  def handle_call(:record_stop, _from, state),
    do: {:reply, {:error, "nothing is recording; record_start first"}, state}

  def handle_call(:trace_stop, _from, %{trace: nil} = state),
    do: {:reply, {:error, "no trace is recording; trace_start one first"}, state}

  # The trace waits for steps still running before it finishes; the endpoint doesn't wait
  # with it, so commands arriving meanwhile run (untraced) at once.
  def handle_call(:trace_stop, from, %{trace: {trace, ref}} = state) do
    Process.demonitor(ref, [:flush])
    spawn(fn -> GenServer.reply(from, stop_trace(trace)) end)
    {:noreply, %{state | trace: nil}}
  end

  defp video_opts(args),
    do: for({key, arg} <- [fps: "fps", max_s: "video_max_s"], args[arg], do: {key, args[arg]})

  defp stop_recording(recorder) do
    %{name: name, steps: steps, path: path} = GPUI.Inspector.record_stop(recorder)
    {:ok, %{name: name, steps: length(steps), path: path, flow: %{name: name, steps: steps}}}
  catch
    :exit, reason ->
      {:error, "the recording ended before it could be stopped: #{inspect(reason)}"}
  end

  defp stop_trace(trace) do
    {:ok, Trace.stop(trace)}
  catch
    :exit, reason -> {:error, "the trace ended before it could be stopped: #{inspect(reason)}"}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, trace, _reason}, %{trace: {trace, ref}} = state),
    do: {:noreply, %{state | trace: nil}}

  def handle_info({:DOWN, ref, :process, recorder, _reason}, %{recording: recording} = state)
      when recording in [{recorder, ref}, {:stopping, recorder, ref}],
      do: {:noreply, %{state | recording: nil}}

  def handle_info({:DOWN, ref, :process, _runtime, _reason}, %{runtime_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, _ref, :process, _other, _reason}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, _reason}, state), do: {:stop, :normal, state}

  @impl GenServer
  def terminate(_reason, state) do
    File.rm(state.file)
    :gen_tcp.close(state.socket)
    :ok
  end

  # `GPUI_INSPECT_FILE` names the file instead (a test harness that started the app reads
  # it from there); else one per runtime in `directory/0`.
  defp write_endpoint(port, token, app) do
    file =
      case System.get_env("GPUI_INSPECT_FILE") do
        path when path not in [nil, ""] ->
          File.mkdir_p!(Path.dirname(path))
          path

        _ ->
          dir = directory()
          File.mkdir_p!(dir)
          File.chmod(dir, 0o700)
          Path.join(dir, "#{System.pid()}-#{System.unique_integer([:positive])}.json")
      end

    body =
      JSON.encode!(%{
        port: port,
        token: token,
        app: inspect(app),
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })

    File.write!(file, body)
    File.chmod(file, 0o600)
    file
  end

  defp accept(socket, runtime, token, server) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        pid = spawn(fn -> serve(client, runtime, token, server) end)
        :gen_tcp.controlling_process(client, pid)
        accept(socket, runtime, token, server)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept(socket, runtime, token, server)
    end
  end

  defp serve(client, runtime, token, server) do
    case :gen_tcp.recv(client, 0) do
      {:ok, line} ->
        reply = line |> handle_line(runtime, token, server) |> encode!()
        :gen_tcp.send(client, [reply, "\n"])
        serve(client, runtime, token, server)

      {:error, _closed} ->
        :gen_tcp.close(client)
    end
  end

  defp handle_line(line, runtime, token, server) do
    with {:ok, %{} = request} <- JSON.decode(line),
         ^token <- request["token"] do
      cmd = request["cmd"]
      result = dispatch(server, runtime, cmd, request["args"] || %{}, request["trace"] != false)
      %{ok: true, result: reply(cmd, result)}
    else
      {:error, _decode} -> %{ok: false, error: "the request is not a JSON object"}
      {:ok, _not_an_object} -> %{ok: false, error: "the request is not a JSON object"}
      _wrong_token -> %{ok: false, error: "wrong token"}
    end
  catch
    # Any failure is the client's answer, whatever raised it.
    kind, reason -> %{ok: false, error: error_message(kind, reason, __STACKTRACE__)}
  end

  # Starting and stopping a trace is the endpoint's own state; every other command is
  # recorded while a trace runs, unless the request opted out.
  defp dispatch(server, _runtime, cmd, args, _traced?)
       when cmd in ~w(trace_start trace_stop record_start record_stop) do
    request =
      case cmd do
        "trace_start" -> {:trace_start, args}
        "record_start" -> {:record_start, args}
        "trace_stop" -> :trace_stop
        "record_stop" -> :record_stop
      end

    case GenServer.call(server, request, 120_000) do
      {:ok, result} -> result
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp dispatch(server, runtime, cmd, args, traced?) do
    case traced? && GenServer.call(server, :trace) do
      trace when is_pid(trace) -> traced(trace, runtime, cmd, args)
      _untraced -> run(runtime, cmd, args)
    end
  end

  # A trace that finished between looking it up and starting the step: run untraced.
  defp traced(trace, runtime, cmd, args) do
    Trace.run(trace, cmd, args)
  catch
    :exit, :trace_ended -> run(runtime, cmd, args)
  end

  @doc false
  # The message a client gets for a command that failed in any way.
  @spec error_message(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def error_message(:error, reason, stacktrace),
    do: Exception.message(Exception.normalize(:error, reason, stacktrace))

  def error_message(:exit, reason, _stacktrace),
    do: "the application didn't answer: #{inspect(reason)}"

  def error_message(:throw, value, _stacktrace), do: "uncaught throw: #{inspect(value)}"

  @environment_scale %{
    "oneOf" => [
      %{"type" => "number", "exclusiveMinimum" => 0},
      %{"type" => "string", "enum" => ["system"]}
    ],
    "description" => "A scale (1.0 = as written) or \"system\"."
  }

  @window %{"type" => "integer", "description" => "Window id (default: the first window)."}
  @timeout %{
    "type" => "integer",
    "description" => "Milliseconds to wait for the target to be actionable (default 5000)."
  }
  @force %{
    "type" => "boolean",
    "description" => "Skip the actionability checks (visible, stable, enabled, receives input)."
  }
  @modifiers %{
    "type" => "array",
    "items" => %{"type" => "string", "enum" => Inspector.modifiers()},
    "description" => "Modifiers held: primary is cmd on macOS and ctrl elsewhere."
  }
  @button %{"type" => "string", "enum" => ~w(left right middle), "description" => "Default left."}
  @selector_properties %{
    "role" => %{
      "type" => "string",
      "description" =>
        "Accessibility role: button, textbox, checkbox, switch, combobox, slider, tab, " <>
          "listitem, dialog, img, text, ... (a clickable element without a role is a button)."
    },
    "name" => %{"type" => "string", "description" => "Accessible name (label, else its text)."},
    "text" => %{"type" => "string", "description" => "A text run's text, or a control's label."},
    "label" => %{"type" => "string", "description" => "Accessibility label."},
    "test_id" => %{"type" => "string", "description" => "The element's id, exactly."},
    "tag" => %{"type" => "string", "description" => "Tag: div, text, input, ui_button, ..."},
    "has_text" => %{"type" => "string", "description" => "Text anywhere inside the element."},
    "within" => %{"description" => "Another target the element must be inside."},
    "nth" => %{
      "type" => "integer",
      "description" => "Which match, in document order: 0 first, -1 last."
    },
    "exact" => %{
      "type" => "boolean",
      "description" =>
        "Match name/text/label/has_text whole and case-sensitively (default: case-insensitive substring)."
    },
    "position" => %{
      "type" => "array",
      "items" => %{"type" => "number"},
      "minItems" => 2,
      "maxItems" => 2,
      "description" =>
        "[x, y] in points from the element's top-left where the action lands (default: its center), " <>
          "e.g. the left edge of a drop target to drop before it."
    }
  }
  @target %{
    "description" =>
      "The element to act on: an element id or #id (as aria_snapshot writes it), " <>
        "accessibility label or a text run's exact text (a string); [x, y] window points; " <>
        "or a selector object such as " <>
        ~s({"role": "button", "name": "Save"} or {"text": "/^Total/i", "within": "summary"}) <>
        ". Text values written /pattern/flags are regular expressions. A selector must match " <>
        "one element unless it sets nth; errors list the matches or the closest candidates.",
    "oneOf" => [
      %{"type" => "string"},
      %{"type" => "array", "items" => %{"type" => "number"}, "minItems" => 2, "maxItems" => 2},
      %{"type" => "object", "properties" => @selector_properties, "additionalProperties" => false}
    ]
  }
  @action_result "Returns the events the app handled and an effect: {handled, assigns_changed, " <>
                   "redrawn, stub_calls, verdict}; a verdict of \"no effect: nothing handled\" means nothing answered."
  @window_state_result "Waits (timeout, default 5000 ms) until the window system reports the " <>
                         "change and returns the window's state {minimized, maximized, " <>
                         "fullscreen, display, scale, screen, size} and the events the app " <>
                         "handled; views hear handle_window_event(:state, ...). Headless " <>
                         "windows simulate the state; on Linux X11 it needs a window manager."
  @waits "Waits (timeout, default 5000 ms) until the target"

  @specs [
    %{
      name: "specs",
      description: "These command descriptions with JSON-Schema arguments.",
      args: %{}
    },
    %{
      name: "windows",
      description:
        "The app's windows: id, title, size (its content now, window points), platform, screen " <>
          "bounds (points), scale and whether focused; the native handle, the process's pid, " <>
          "dpi, icon ({set, sizes}: whether it shows the application icon and its pixel " <>
          "sizes) and app_id (Windows AppUserModelID, Linux WM_CLASS / Wayland app_id, macOS " <>
          "bundle id); its state: minimized (null on Wayland, which doesn't tell), maximized, " <>
          "fullscreen and the display it is on (an id of displays).",
      args: %{}
    },
    %{
      name: "displays",
      description:
        "The displays windows can be on, primary first: id (what move_window takes), bounds " <>
          "[x, y, width, height] in screen points, visible (without menu bar, dock, taskbar " <>
          "or panels) and primary.",
      args: %{}
    },
    %{
      name: "aria_snapshot",
      description:
        ~s(Start here. The window as an accessibility outline, one line per visible element ) <>
          ~s(with a role: `- button "Save" #save [disabled]`, `- textbox "Title" #title: value`, ) <>
          ~s(`- checkbox "Agree" #agree [checked]`, `- text: ...`, nested as on screen. A `#id` ) <>
          ~s(is a target as it is \("save"\), which tells apart elements with the same name; ) <>
          ~s(otherwise use the role and name in a selector \({"role": "button", "name": "Save"}\). ) <>
          ~s(Returns {snapshot}; format "tree" returns {nodes} instead.),
      args: %{
        "within" => Map.put(@target, "description", "Limit to this element's subtree."),
        "format" => %{"type" => "string", "enum" => ~w(yaml tree)},
        "window" => @window
      }
    },
    %{
      name: "tab_order",
      description:
        "The keyboard focus order as a person pressing Tab gets it: from nothing focused, " <>
          "presses Tab until focus comes back to the first stop, then Shift+Tab, and puts " <>
          "the focus back (restored). Returns {stops: [{id, role, name, tag, rect, " <>
          "visible}], reverse, complete, problems: [{kind, message, element}], restored}; " <>
          "problem kinds: trap (Tab doesn't move on, or cycles in a region), incomplete, " <>
          "hidden (a stop with no size, outside the window or clipped), lost (focus went to " <>
          "nothing), unidentified (a control without an id, or a part of one), double (Tab " <>
          "stays on a control for more than one press), reverse (Shift+Tab isn't Tab " <>
          "reversed). The app sees the key presses.",
      args: %{
        "max" => %{"type" => "integer", "description" => "Presses each way (default 50)."},
        "reverse" => %{"type" => "boolean", "description" => "Walk Shift+Tab too (default true)."},
        "window" => @window
      }
    },
    %{
      name: "a11y_audit",
      description:
        "Accessibility problems in the window, each {rule, severity, element {id, role, " <>
          "name, tag, rect}, message, fix}: name (control without an accessible name), " <>
          "label (input without a label; a placeholder alone is a warning), alt (image " <>
          "without a text alternative), role (click handler without a role), state " <>
          "(checkbox without checked state, slider without value, tab without selected), " <>
          "duplicate_id, keyboard (focusable but Tab never reaches it), focus_trap, " <>
          "focus_hidden, focus_order (warnings), contrast (below WCAG AA 4.5:1, 3:1 for " <>
          "large text; source style = resolved colors, pixels = measured in a capture " <>
          "where styles can't tell; with a modal dialog open only text in it is measured, " <>
          "the page behind it being inert and dimmed: contrast.behind_modal counts what was " <>
          "left out and modal names the dialog). Walks the Tab order for the keyboard rules. " <>
          "Run it after a UI change; expect {\"a11y\": {\"max\": 0}} fails a flow on findings.",
      args: %{
        "rules" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Only these rule ids."
        },
        "exclude" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Every rule but these."
        },
        "within" => Map.put(@target, "description", "Limit the findings to this element."),
        "pixels" => %{
          "type" => "boolean",
          "description" => "Measure contrast in a capture where styles can't tell (default true)."
        },
        "window" => @window
      }
    },
    %{
      name: "os_a11y",
      description:
        "What the operating system's accessibility API gives screen readers for the " <>
          "window (UI Automation on Windows, NSAccessibility on macOS, AT-SPI on Linux), " <>
          "compared with aria_snapshot. Returns {platform, api, window, snapshot (the OS tree as an " <>
          "aria_snapshot outline; format \"tree\" returns {nodes} with each node's native " <>
          "role and rect), differences: [{kind, element {role, name, id}, inspector, os, " <>
          "message}], counts, compared {inspector, os, paired}, focus {compared, reason}}. " <>
          "Kinds: missing (not exposed to the OS), extra (only the OS has it), role, name, " <>
          "description, value, state, live, order (read in another place), focus (OS focus " <>
          "elsewhere; compared only while the window is the foreground one). Turns the " <>
          "app's accessibility on, as a screen reader does.",
      args: %{
        "format" => %{"type" => "string", "enum" => ~w(yaml tree)},
        "window" => @window
      }
    },
    %{
      name: "announcements",
      description:
        "What a screen reader would have announced from live regions (accessibility_live " <>
          "polite/assertive, role status) when their text changed, recorded continuously " <>
          "while inspection is on: {announcements: [{seq, time, politeness, text, previous, " <>
          "window, id, role}], mark}. since: a mark for only newer ones; clear: true forgets " <>
          "them once returned (do it before an action, then expect {\"announced\": TEXT}).",
      args: %{
        "since" => %{"type" => "integer", "description" => "A mark from an earlier call."},
        "clear" => %{"type" => "boolean"},
        "window" => @window
      }
    },
    %{
      name: "find",
      description:
        "Elements matching query, in paint order, each with id, index, tag, x, y, width, height " <>
          "(window points), features (click, drag_source, drop_target, file_drop, pointer, " <>
          "focus, scroll), role, name, label, text and state: visible, enabled, checked, " <>
          "selected, expanded, value, focused, editable. An element with state styles lists them in " <>
          "states (Tailwind variant => paint, e.g. {\"hover\": {\"background\": \"#f1f5f9\"}}), " <>
          "and it and a group list the states holding now in interaction (hover, active, " <>
          "focus, focus-visible, focus-within, group-hover[/name], group-active[/name]); one a " <>
          "state hides is not visible. A scrollable area has scroll: offset and max " <>
          "([x, y] points) and its scrollbar's thumb [x, y, width, height] (drag it to " <>
          "scroll). A string query matches id, label, name or " <>
          "text by case-insensitive substring; a selector object matches as targets do: every " <>
          "match, or with nth only that one ([] when there is no nth match). Returns the " <>
          "array of elements itself, not an object.",
      args: %{
        "query" => Map.put(@target, "description", "String or selector object."),
        "window" => @window
      },
      required: ["query"]
    },
    %{
      name: "layout",
      description:
        "Every laid-out element of the last frame (as find returns them) with the window's width and height.",
      args: %{"window" => @window}
    },
    %{
      name: "tree",
      description:
        "The rendered tree: tag, id, text, label, events (phx-* names), drag_id and, when laid out, " <>
          "bounds, features and state. Without all, nodes without any of those are flattened away.",
      args: %{"all" => %{"type" => "boolean"}, "window" => @window}
    },
    %{
      name: "at",
      description:
        "What is under a window point: the stack of elements topmost first, and per interaction " <>
          "(click, drag_source, drop_target, file_drop, pointer, focus, scroll) the element " <>
          "that would take it.",
      args: %{"x" => %{"type" => "number"}, "y" => %{"type" => "number"}, "window" => @window},
      required: ["x", "y"]
    },
    %{
      name: "screenshot",
      description:
        "PNG of the window, or of one element with `target` (any target; scrolled into view " <>
          "first). The app renders its last frame offscreen, so it works whether or not the " <>
          "window is visible or covered, identically on macOS, Windows and Linux. With `path` the " <>
          "PNG is written there and {path, width, height} returned; without, the reply is {png: " <>
          "base64, mime: \"image/png\", width, height}. Sizes are pixels (points × the window's scale).",
      args: %{
        "path" => %{
          "type" => "string",
          "description" => "Absolute file path to write the PNG to; omit to get the PNG inline."
        },
        "target" => Map.put(@target, "description", "The element to crop to."),
        "window" => @window
      }
    },
    %{
      name: "dialogs",
      description:
        "Open in-window dialogs: id, title and their buttons (id, label, text), each clickable.",
      args: %{"window" => @window}
    },
    %{
      name: "assigns",
      description:
        "The window's root view assigns, returned as the map itself (not wrapped in an " <>
          "object). Dates and times are ISO 8601 strings.",
      args: %{"window" => @window}
    },
    %{
      name: "events",
      description: "The last events the app handled, newest last.",
      args: %{"limit" => %{"type" => "integer", "description" => "Default 50."}}
    },
    %{
      name: "click",
      description:
        "Click the target's centre (move, press, release). #{@waits} is visible (scrolled into " <>
          "view), stable, enabled and would receive the click; on timeout the error names the " <>
          "failing check and what covers it. On a select, combobox, tabs, or radio group, " <>
          "option chooses that option, as select_option does. #{@action_result}",
      args: %{
        "target" => @target,
        "option" => %{
          "type" => "string",
          "description" =>
            "An option (label or value) to choose in a select, combobox, tabs, or radio group."
        },
        "modifiers" => @modifiers,
        "button" => @button,
        "click_count" => %{"type" => "integer"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "dblclick",
      description: "Double-click the target; waits as click does. #{@action_result}",
      args: %{
        "target" => @target,
        "modifiers" => @modifiers,
        "button" => @button,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "hover",
      description:
        "Move the pointer over the target. #{@waits} is visible, stable and would receive it. #{@action_result}",
      args: %{
        "target" => @target,
        "modifiers" => @modifiers,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "fill",
      description:
        "Replace an input's text: focus it, select all, type text a key at a time (controlled " <>
          "inputs see each keystroke). #{@waits} is visible, enabled and editable, then until it " <>
          "shows the text; fails with the value shown if the app rewrote it. #{@action_result}",
      args: %{
        "target" => @target,
        "text" => %{"type" => "string"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "text"]
    },
    %{
      name: "clear",
      description: "Empty an input (fill with \"\"). #{@action_result}",
      args: %{"target" => @target, "timeout" => @timeout, "force" => @force, "window" => @window},
      required: ["target"]
    },
    %{
      name: "check",
      description:
        "Check a checkbox or switch: no-op (verdict \"no action: already checked\") when it is; " <>
          "else click it and wait until it reads checked, failing if it doesn't. #{@action_result}",
      args: %{"target" => @target, "timeout" => @timeout, "force" => @force, "window" => @window},
      required: ["target"]
    },
    %{
      name: "uncheck",
      description: "Uncheck a checkbox or switch; as check. #{@action_result}",
      args: %{"target" => @target, "timeout" => @timeout, "force" => @force, "window" => @window},
      required: ["target"]
    },
    %{
      name: "select_option",
      description:
        "Choose an option (its value or label) in a select, combobox, tabs, or radio group " <>
          "(ui_select, ui_combobox, ui_tabs, ui_radio_group), then wait until it shows the " <>
          "value. Errors list the options. #{@action_result}",
      args: %{
        "target" => @target,
        "option" => %{"type" => "string"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "option"]
    },
    %{
      name: "press",
      description:
        "Press a keystroke through the window's key bindings and focused input: enter, escape, " <>
          "tab, down, backspace, shift-tab, ctrl-s, cmd-s, primary-s (cmd on macOS, ctrl " <>
          "elsewhere). With target, focus that element first. hold (ms) or repeat (count) " <>
          "holds the key down with the OS's auto-repeat (first repeat after 500 ms, then " <>
          "every 33 ms, at most 60 s) before releasing it; release: false leaves it down " <>
          "and a later press of it with held: true goes on holding it (alone: releases it). " <>
          @action_result,
      args: %{
        "key" => %{"type" => "string"},
        "target" => @target,
        "modifiers" => @modifiers,
        "hold" => %{
          "type" => "integer",
          "description" => "Hold the key down this many ms, auto-repeating, then release."
        },
        "repeat" => %{
          "type" => "integer",
          "description" => "Hold the key down for this many auto-repeated key downs."
        },
        "held" => %{
          "type" => "boolean",
          "description" =>
            "The key is still down from a press with release: false: no new key down, its " <>
              "auto-repeats go on every 33 ms, then it comes up; alone, it only comes up."
        },
        "release" => %{
          "type" => "boolean",
          "description" =>
            "false: leave the key down after the hold, for a later press with held: true " <>
              "(default true)."
        },
        "window" => @window
      },
      required: ["key"]
    },
    %{
      name: "type",
      description:
        "Type text into the focused input, one keystroke per character; with into, click that " <>
          "target first. Prefer fill to replace a field's text. #{@action_result}",
      args: %{"text" => %{"type" => "string"}, "into" => @target, "window" => @window},
      required: ["text"]
    },
    %{
      name: "compose",
      description:
        "Compose text in an input as an input method (IME) does, through the focused input's " <>
          "input handler (no system IME): text alone shows it marked (being composed, " <>
          "underlined) in place of the marked text, again updates it (selection [start, end] " <>
          "in graphemes selects part of it); commit: true puts text in place of the marked " <>
          "text (without text: keeps the marked text), ending the composition; cancel: true " <>
          "removes the marked text. dead_keys: true presses text's characters as keys with " <>
          "accents (´ ` ^ ¨ ~ ˚ ¸ ˇ ¯ ˘ ˙ ˝ ˛) as dead keys: \"´e\" marks ´, then commits é. " <>
          "The input's value includes marked text but phx-change fires only when the " <>
          "composition ends (none when cancelled), as LiveView in a browser. #{@waits} is " <>
          "visible and enabled; focuses it (fails with no_text_input when nothing focused " <>
          "takes text). Returns the input's value. " <>
          @action_result,
      args: %{
        "target" => @target,
        "text" => %{"type" => "string"},
        "commit" => %{"type" => "boolean"},
        "cancel" => %{"type" => "boolean"},
        "dead_keys" => %{"type" => "boolean"},
        "selection" => %{
          "type" => "array",
          "items" => %{"type" => "integer", "minimum" => 0},
          "minItems" => 2,
          "maxItems" => 2,
          "description" => "[start, end] in graphemes of text: the part an input method converts."
        },
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "focus",
      description:
        "Move keyboard focus to the target without clicking it; fails if it can't take focus. #{@action_result}",
      args: %{"target" => @target, "timeout" => @timeout, "window" => @window},
      required: ["target"]
    },
    %{
      name: "blur",
      description: "Take keyboard focus away from whatever has it. #{@action_result}",
      args: %{"window" => @window}
    },
    %{
      name: "drag",
      description:
        "Press at from, move to to in steps (default 12, a frame apart), release. Returns an " <>
          "outcome: where it dropped, or why not (no drag source under the press, never over a " <>
          "drop target, released over something that is none). #{@action_result}",
      args: %{
        "from" => @target,
        "to" => @target,
        "steps" => %{"type" => "integer"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["from", "to"]
    },
    %{
      name: "drop_files",
      description:
        "Drop files from outside the app onto the target, as dragging them from Finder, " <>
          "Explorer or a file manager does: the drag enters the window at the edge nearest " <>
          "the target carrying paths, moves to it in steps (default 12, a frame apart; drop " <>
          "targets get drag-enter/drag-move and show their drag-over state) and is released " <>
          "there; cancel: true leaves the window without dropping instead (drag-leave, no " <>
          "drop). paths must exist (absolute, or relative to the app's working directory). " <>
          "#{@waits} is visible, stable and would receive it. Returns an outcome: \"dropped " <>
          "on <id>\", or why not (released over something that is no drop target for files " <>
          "(feature file_drop), a drop target without phx-drop, or one that rejected the " <>
          "files). #{@action_result}",
      args: %{
        "target" => @target,
        "paths" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "minItems" => 1,
          "description" => "The files and folders dragged; each must exist."
        },
        "steps" => %{"type" => "integer"},
        "cancel" => %{"type" => "boolean"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "paths"]
    },
    %{
      name: "move",
      description:
        "Low-level: move the pointer to the target without actionability checks; with button, " <>
          "the button counts as held (continuing a down). #{@action_result}",
      args: %{
        "target" => @target,
        "button" => @button,
        "modifiers" => @modifiers,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "down",
      description:
        "Low-level: move to the target and press (and hold) the button. #{@action_result}",
      args: %{
        "target" => @target,
        "button" => @button,
        "modifiers" => @modifiers,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "up",
      description:
        "Low-level: move to the target with the button held and release it. #{@action_result}",
      args: %{
        "target" => @target,
        "button" => @button,
        "modifiers" => @modifiers,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "scroll",
      description:
        "Scroll by dx/dy points with the pointer over the target (positive dy scrolls down). " <>
          "On a pan/zoom viewport it pans; with modifiers [\"primary\"] it zooms around the " <>
          "pointer instead (in for a negative dy), as Ctrl/Cmd + wheel does. Over a " <>
          "scrollable area the result's scrolled gives its target, offset, max and how far " <>
          "it moved; it fails when the area could scroll that way but didn't follow the " <>
          "delta. #{@action_result}",
      args: %{
        "target" => @target,
        "dx" => %{"type" => "number"},
        "dy" => %{"type" => "number"},
        "modifiers" => @modifiers,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "pinch",
      description:
        "Pinch on the target as two fingers on a trackpad do, magnifying by factor " <>
          "(2 doubles, 0.5 halves) around the pointer: aim at [x, y] to zoom around that " <>
          "point. A pan/zoom viewport zooms; the result carries its view after " <>
          "(pan_zoom: pan_x, pan_y, scale, zoom). cancel: true cancels the pinch after its " <>
          "steps, which puts the view back. factor may be a list: each step's " <>
          "magnification in turn, as a recorded pinch that turned back replays. #{@action_result}",
      args: %{
        "target" => @target,
        "factor" => %{
          "oneOf" => [
            %{"type" => "number", "exclusiveMinimum" => 0},
            %{
              "type" => "array",
              "minItems" => 1,
              "items" => %{"type" => "number", "exclusiveMinimum" => 0}
            }
          ]
        },
        "steps" => %{"type" => "integer", "description" => "Default 1, a frame apart."},
        "cancel" => %{"type" => "boolean"},
        "modifiers" => @modifiers,
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target", "factor"]
    },
    %{
      name: "swipe",
      description:
        "Swipe two fingers across a trackpad over the target, as the platforms report it: a " <>
          "scroll gesture that starts, moves in steps and ends, the content following the " <>
          "fingers. direction is where the fingers go: left pages a sideways area to the " <>
          "right, up scrolls down. A <scroll> or pan/zoom viewport follows it as a wheel; " <>
          "the result carries scrolled as scroll's does. Back/forward page navigation swipes " <>
          "reach GPUI as navigation-button presses, which templates don't handle. " <>
          @action_result,
      args: %{
        "target" => @target,
        "direction" => %{"type" => "string", "enum" => ~w(left right up down)},
        "distance" => %{"type" => "number", "description" => "Points (default 200)."},
        "steps" => %{"type" => "integer", "description" => "Default 5, a frame apart."},
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["target", "direction"]
    },
    %{
      name: "long_press",
      description:
        "Press the target and hold it for duration ms (default 800) before releasing, as a " <>
          "person's press-and-hold: the app gets the press, then the release after the hold " <>
          "(a phx-pointer container hears down, then up; a click lands on the release). " <>
          "touch: true holds a finger on a touch screen instead, which GPUI makes a tap " <>
          "when it lifts (it recognizes taps and pans, not long presses). " <> @action_result,
      args: %{
        "target" => @target,
        "duration" => %{"type" => "integer", "minimum" => 0},
        "touch" => %{"type" => "boolean"},
        "timeout" => @timeout,
        "force" => @force,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "touch",
      description:
        "Touch the target with a finger on a touch screen: GPUI makes a touch that stays " <>
          "put a tap (a click) and one that moves a pan (a scroll of what is under where it " <>
          "started, content following the finger). by [dx, dy] moves the finger that far " <>
          "in steps a frame apart, lifting it once it stopped (no fling); hold keeps it down " <>
          "ms first. A finger moving up scrolls down. Over a scrollable area the result " <>
          "carries scrolled. " <> @action_result,
      args: %{
        "target" => @target,
        "by" => %{
          "type" => "array",
          "items" => %{"type" => "number"},
          "minItems" => 2,
          "maxItems" => 2
        },
        "steps" => %{"type" => "integer", "description" => "Default 10."},
        "hold" => %{"type" => "integer", "minimum" => 0},
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["target"]
    },
    %{
      name: "scroll_to",
      description:
        "Scroll the scrollable areas holding the target until it is in view (an item a " <>
          "virtual list or sidebar doesn't draw too: the list scrolls to it); returns its " <>
          "bounds and the scrolled area's target, offset and max.",
      args: %{"target" => @target, "timeout" => @timeout, "window" => @window},
      required: ["target"]
    },
    %{
      name: "resize",
      description:
        "Resize the window's content to width × height points, as dragging its edge would. " <>
          "Returns the size it has after. #{@action_result}",
      args: %{
        "width" => %{"type" => "number"},
        "height" => %{"type" => "number"},
        "window" => @window
      },
      required: ["width", "height"]
    },
    %{
      name: "activate",
      description: "Bring the window and app to the front with keyboard focus. #{@action_result}",
      args: %{"window" => @window}
    },
    %{
      name: "close",
      description:
        "Ask to close the window, as its close button does; the view may refuse. Returns {closed, events}.",
      args: %{"timeout" => @timeout, "window" => @window}
    },
    %{
      name: "minimize",
      description:
        "Minimize the window, as its minimize button does; it then draws nothing (reading " <>
          "its layout fails) until restore. Wayland doesn't report it: minimized stays null. " <>
          @window_state_result,
      args: %{"timeout" => @timeout, "window" => @window}
    },
    %{
      name: "restore",
      description:
        "Restore a minimized window, as clicking it in the Dock or taskbar does (Wayland: " <>
          "only if the compositor honours the app's activation request). " <>
          @window_state_result,
      args: %{"timeout" => @timeout, "window" => @window}
    },
    %{
      name: "maximize",
      description:
        "Maximize the window (macOS: zoom) to its display's visible area. " <>
          @window_state_result,
      args: %{"timeout" => @timeout, "window" => @window}
    },
    %{
      name: "unmaximize",
      description: "Give a maximized window its size before back. " <> @window_state_result,
      args: %{"timeout" => @timeout, "window" => @window}
    },
    %{
      name: "fullscreen",
      description:
        "Enter fullscreen (macOS: a Space of its own; about a second), or leave it with " <>
          "exit: true. " <> @window_state_result,
      args: %{"exit" => %{"type" => "boolean"}, "timeout" => @timeout, "window" => @window}
    },
    %{
      name: "move_window",
      description:
        "Move the window's top-left corner (its frame's; see windows' screen) to x, y screen " <>
          "points, as dragging its title bar does. With display (an id of displays) x, y " <>
          "are from that display's top-left, and without them the window is centred in its " <>
          "visible area: that moves it to another display, whose scale it takes. Wayland " <>
          "doesn't let an app move its windows. " <> @window_state_result,
      args: %{
        "x" => %{"type" => "number"},
        "y" => %{"type" => "number"},
        "display" => %{"type" => "integer"},
        "timeout" => @timeout,
        "window" => @window
      }
    },
    %{
      name: "menus",
      description:
        "The application menu bar: each menu's name and items (label, command, shortcut). Needs GPUI_INSPECT=1.",
      args: %{}
    },
    %{
      name: "menu",
      description:
        ~s(Choose a menu item by path [menu, item], e.g. ["File", "Save"] \(case-insensitive\); ) <>
          "its command reaches the window as choosing it from the menu bar does. #{@action_result}",
      args: %{
        "path" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "minItems" => 2,
          "maxItems" => 2
        },
        "window" => @window
      },
      required: ["path"]
    },
    %{
      name: "file_chooser",
      description:
        "Answers the app's next system file dialog (open/save/folder): paths (chosen files) or " <>
          "cancel: true. Call it BEFORE the action that opens the dialog; that dialog then doesn't " <>
          "open and the app receives the answer. A dialog opened with nothing queued is the OS's " <>
          "own, which an agent can't answer. An answer no dialog used stays queued for the next " <>
          "one: clear: true drops them all. Without arguments, reports the queued answers.",
      args: %{
        "paths" => %{"type" => "array", "items" => %{"type" => "string"}},
        "cancel" => %{"type" => "boolean"},
        "clear" => %{"type" => "boolean"}
      }
    },
    %{
      name: "opened",
      description:
        "What the app asked the system to open, oldest first (the last 100): each " <>
          "{kind, target} with kind url (a URL for its handler, e.g. the browser), path (a " <>
          "file or folder for its default app) or reveal (a path to show in the file " <>
          "manager). A headless app opens " <>
          "none of them on the screen; this is where they show up. clear: true also forgets " <>
          "them, so the next call lists only newer ones. Needs GPUI_INSPECT=1.",
      args: %{"clear" => %{"type" => "boolean"}}
    },
    %{
      name: "stub",
      description:
        "Control registered dependency fakes (GPUI.Stub): with turns fake `name` on with a " <>
          "scenario name or JSON value; emit makes an active fake send an event (with optional " <>
          "args) into its registered sink; reset: true switches fake `name` off (or every fake " <>
          "when name is omitted) and clears its call log. Replayable in flows.",
      args: %{
        "name" => %{
          "type" => "string",
          "description" => "Registered stub name (omit with reset: true to reset all stubs)."
        },
        "with" => %{
          "description" => "Scenario name or JSON value passed to the fake's init/1."
        },
        "emit" => %{
          "type" => "string",
          "description" => "Event name passed to the active fake's handle_emit/3."
        },
        "args" => %{
          "type" => "object",
          "description" => "JSON arguments for emit (default {})."
        },
        "reset" => %{
          "type" => "boolean",
          "description" => "Switch the stub (or all stubs) off and clear its call log."
        }
      }
    },
    %{
      name: "stubs",
      description:
        "List registered dependency stubs (GPUI.Stub): each reports its name, doc, scenarios, " <>
          "whether it is active, what it is set to (`with`), and its recorded calls (last 200, " <>
          "each {fun, args, result, at_ms}). Pass name to read one stub; clear: true forgets " <>
          "the returned stubs' recorded calls.",
      args: %{
        "name" => %{"type" => "string", "description" => "Limit to this registered stub."},
        "clear" => %{"type" => "boolean", "description" => "Clear recorded calls after reading."}
      }
    },
    %{
      name: "perf",
      description:
        "How fast each window drew and how much memory the app holds since a mark: per " <>
          "window the frames drawn, avg_ms / p95_ms / max_ms build-and-paint time and slow " <>
          "frames (over slow_ms, default 16.7); memory beam_mb and rss_mb (the process's " <>
          "resident memory) with their growth since the mark. Without the mark, frames since " <>
          "each window opened. mark: NAME also takes a mark, after a garbage collection, and " <>
          "the reply's memory is the mark's (memory.after_gc: true, as with gc: true): mark " <>
          "after warming the app up, act, then perf since: NAME or expect perf. Traces " <>
          "record this per step.",
      args: %{
        "since" => %{
          "type" => "string",
          "description" => "The mark to measure from (default \"default\")."
        },
        "mark" => %{
          "type" => ["string", "boolean"],
          "description" => "Take this mark after measuring (true: \"default\")."
        },
        "slow_ms" => %{
          "type" => "number",
          "description" => "Frames slower than this many ms count as slow (default 16.7)."
        },
        "gc" => %{
          "type" => "boolean",
          "description" => "Collect garbage before reading memory."
        },
        "window" => @window
      }
    },
    %{
      name: "coverage",
      description:
        "What testing touched and what it never did. start: NAME (true: \"default\") begins " <>
          "a collection: from then on every tree the app renders and every event its views " <>
          "handle is counted. Without start or stop it reports collection since (default " <>
          "\"default\") so far; stop: NAME reports and ends it. The report, per window root " <>
          "view module: events (each phx-* event its rendered trees or templates bind, " <>
          "with bindings, locations (file, line), rendered, elements and times handled), " <>
          "never_handled (bound handlers nothing reached, each with the file and line it " <>
          "is bound at; a branch that never rendered counts too), " <>
          "never_acted (elements with handlers none of whose events ran, with a target), " <>
          "handled_unbound; never_rendered (the app's view modules never a window's root); " <>
          "summary and summary_line. cover: true on start also runs the app's compiled " <>
          "modules under Erlang's :cover (slower, until the app stops): cover.modules " <>
          "lists lines run since the start, uncovered_lines and functions_never_called. " <>
          "Traces write one to <dir>/coverage.json; mix gpui.smoke and mix gpui.monkey " <>
          "print its summary line.",
      args: %{
        "start" => %{
          "type" => ["string", "boolean"],
          "description" => "Start (or restart) this collection (true: \"default\")."
        },
        "stop" => %{
          "type" => ["string", "boolean"],
          "description" => "Report this collection and end it (true: \"default\")."
        },
        "since" => %{
          "type" => "string",
          "description" => "The collection to report (default \"default\")."
        },
        "cover" => %{
          "type" => "boolean",
          "description" => "With start: also cover-compile the app's modules (Erlang :cover)."
        },
        "path" => %{
          "type" => "string",
          "description" => "Absolute path to also write the report to as JSON."
        }
      }
    },
    %{
      name: "clock",
      description:
        "Control animation time for stable screenshots: pause (animations hold their frame, " <>
          "the caret stops blinking and is hidden), advance ms (move stopped time forward by " <>
          "exactly that much; pauses first if running), finish (finite animations at their " <>
          "end, repeating ones like spinners at their start, caret hidden, until resume), " <>
          "resume (time runs again from where it stopped). Give one action; none reads the " <>
          "clock. caret: \"initial\" draws the caret steadily instead of hiding it (while " <>
          "running: blinking as usual). Applies to every window; returns once they have " <>
          "drawn a frame at the new time, with {state: running | paused | finished, now_ms, caret}.",
      args: %{
        "pause" => %{"type" => "boolean"},
        "resume" => %{"type" => "boolean"},
        "finish" => %{"type" => "boolean"},
        "advance" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" => "Milliseconds to move paused animation time forward."
        },
        "caret" => %{"type" => "string", "enum" => ~w(hide initial)}
      }
    },
    %{
      name: "ui_scale",
      description:
        "The app's UI scale: how much bigger than written its templates' lengths (sizes, " <>
          "fonts, spacing) are. scale sets it (a number) or \"system\" makes it follow the " <>
          "system's text size from then on; none reads it. A change lays every window out " <>
          "again, tells each root view {:ui_scale, scale} and returns once the app is quiet " <>
          "and drawn. Returns {ui_scale, system} (system: whether it follows the system's text size).",
      args: %{"scale" => @environment_scale}
    },
    %{
      name: "text_scale",
      description:
        "The system's text size setting as the app reads it (1.0 = default). scale simulates " <>
          "the user changing it (a number); \"system\" ends the simulation; none reads it. " <>
          "An app with ui_scale: :system reacts exactly as to a real change (lays out at the " <>
          "new scale, root views hear {:ui_scale, scale}); any other app doesn't follow the " <>
          "text size, so nothing changes on screen: system is false and a note says so (use " <>
          "ui_scale there). The OS setting is never touched. Returns {text_scale, simulated, " <>
          "ui_scale, system, note?} once the app is quiet and drawn.",
      args: %{"scale" => @environment_scale}
    },
    %{
      name: "display_scale",
      description:
        "The displays' scale factor (DPI / 96: 2.0 on a Retina or 200 % display) as the app " <>
          "sees it. scale simulates every display changing to it, as moving the windows to " <>
          "a display of that DPI does: each window lays out, rasterises and draws at it " <>
          "(screenshots too), keeping its size in points, and views hear " <>
          "handle_window_event(:state, ...) with the new scale; \"system\" ends the " <>
          "simulation; none reads it. The OS setting is never touched. Returns {scale, dpi, " <>
          "simulated} once every window drew at it.",
      args: %{"scale" => @environment_scale, "timeout" => @timeout, "window" => @window}
    },
    %{
      name: "appearance",
      description:
        "The light or dark appearance the app's windows report. mode light or dark makes " <>
          "every window report it as if the system's appearance changed (views hear " <>
          ":appearance, themes that follow it follow); system goes back to the system's; " <>
          "none reads it. The OS setting is never touched. Returns {appearance, simulated} " <>
          "once the app is quiet and drawn.",
      args: %{"mode" => %{"type" => "string", "enum" => ~w(light dark system)}}
    },
    %{
      name: "clipboard",
      description:
        "The app's clipboard: set puts text on it (the app's Cmd/Ctrl+V pastes it), clear: " <>
          "true empties it, none reads it. Returns {text} (null when it holds no text). " <>
          "Headless it is the process's own clipboard; otherwise the system's.",
      args: %{"set" => %{"type" => "string"}, "clear" => %{"type" => "boolean"}}
    },
    %{
      name: "expect",
      description:
        "Assert, retrying each frame until it holds or timeout (default 5000 ms). Give one of: " <>
          "text (contains, case-insensitive: \"Saved\" passes on \"changes saved\", so prefer " <>
          "exact: true for the whole string, or a /regex/), value, visible, " <>
          "hidden (absent counts), enabled, disabled, checked, focused, selected, expanded " <>
          "(an element not saying so is false), interaction (a state " <>
          "such as hover, active, focus-visible or group-hover/row, or a list that must all " <>
          "hold; [] for none), count (matches of target), " <>
          "assigns (a key path) with equals (no target), or screenshot. Returns {pass: true, " <>
          "assertion, observed} (and a note when text passed on a part of the text only); " <>
          "fails with the last observed value. screenshot NAME compares the window " <>
          "(or target) with the baseline image <app cwd>/test/screenshots/NAME-<darwin|linux|" <>
          "windows>.png (GPUI_SCREENSHOTS_DIR or dir overrides) once it stops changing, " <>
          "with animations finished and the caret hidden: pixels differ when their color " <>
          "distance exceeds threshold; it passes when at most max_diff_pixels (default 0) or " <>
          "max_diff_pixel_ratio differ. A missing baseline is written from the capture and " <>
          "the assertion fails (check the image, run again); update: true rewrites it. On " <>
          "mismatch NAME-expected/actual/diff.png go to the trace's step (else " <>
          "_build/gpui_screenshots) and the error gives the count and paths. Use it after " <>
          "a visual change, masking what varies between runs (clocks, avatars).",
      args: %{
        "target" => @target,
        "screenshot" => %{
          "type" => "string",
          "description" =>
            "Baseline name (letters, digits, _ . -): asserts the window or target looks like it."
        },
        "max_diff_pixels" => %{
          "type" => "integer",
          "description" => "Screenshot: how many pixels may differ (default 0)."
        },
        "max_diff_pixel_ratio" => %{
          "type" => "number",
          "description" =>
            "Screenshot: the fraction (0..1) of pixels that may differ; with max_diff_pixels the smaller limit."
        },
        "threshold" => %{
          "type" => "number",
          "description" =>
            "Screenshot: per-pixel YIQ color distance from 0 (any change) to 1 that counts as different (default 0.2)."
        },
        "mask" => %{
          "type" => "array",
          "items" => Map.delete(@target, "description"),
          "description" =>
            "Screenshot: targets painted over (magenta) in both images, every element each matches."
        },
        "animations" => %{
          "type" => "string",
          "enum" => ~w(disabled allow),
          "description" =>
            "Screenshot: disabled (default) shows finished animations; allow captures them running."
        },
        "caret" => %{
          "type" => "string",
          "enum" => ~w(hide initial),
          "description" => "Screenshot: hide (default) the text caret, or leave it as drawn."
        },
        "update" => %{
          "type" => "boolean",
          "description" => "Screenshot: write the capture as the baseline when it doesn't match."
        },
        "dir" => %{
          "type" => "string",
          "description" =>
            "Screenshot: the baselines' directory (relative to the app's working directory)."
        },
        "text" => %{"type" => "string"},
        "value" => %{},
        "visible" => %{"type" => "boolean"},
        "hidden" => %{"type" => "boolean"},
        "enabled" => %{"type" => "boolean"},
        "disabled" => %{"type" => "boolean"},
        "checked" => %{"type" => "boolean"},
        "focused" => %{"type" => "boolean"},
        "selected" => %{"type" => "boolean"},
        "expanded" => %{"type" => "boolean"},
        "interaction" => %{
          "type" => ["string", "array"],
          "items" => %{"type" => "string"},
          "description" =>
            "State styles' states that hold now: hover, active, focus, focus-visible, " <>
              "focus-within, group-hover[/name], group-active[/name]."
        },
        "count" => %{"type" => "integer"},
        "assigns" => %{"type" => "array", "items" => %{"type" => ["string", "integer"]}},
        "equals" => %{
          "description" =>
            "The value assigns at the path must equal; a set (MapSet) equals a list of its " <>
              "elements in any order, a tuple the list of its elements."
        },
        "tab_order" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Tab visits exactly these stops in order: ids or accessible names (case-insensitive) or /regex/."
        },
        "a11y" => %{
          "type" => "object",
          "description" =>
            "a11y_audit finds at most max (default 0) problems: {max, rules, exclude, " <>
              "severity (\"error\" counts errors only), within, pixels}."
        },
        "announced" => %{
          "type" => "string",
          "description" =>
            "A live region announced this text (contains, case-insensitive; exact; /regex/)."
        },
        "since" => %{
          "type" => "integer",
          "description" => "announced: only announcements after this mark (from announcements)."
        },
        "perf" => %{
          "type" => "object",
          "description" =>
            "Frame times and memory since a perf mark stay within limits, checked once: " <>
              "{max_frame_ms, p95_frame_ms, avg_frame_ms (each window's), slow_frames, " <>
              "min_frames, memory_growth_mb (resident memory), beam_growth_mb, since (mark, " <>
              "default \"default\"), slow_ms}. Memory limits need the mark, e.g. after a warm-up."
        },
        "stub" => %{
          "type" => "object",
          "description" =>
            "A registered stub received a call, retrying until timeout: {name, called (function " <>
              "name), times (exact count; omit for at least once)}.",
          "properties" => %{
            "name" => %{"type" => "string"},
            "called" => %{"type" => "string"},
            "times" => %{"type" => "integer", "minimum" => 0}
          },
          "required" => ["name", "called"],
          "additionalProperties" => false
        },
        "exact" => %{"type" => "boolean"},
        "timeout" => @timeout,
        "window" => @window
      }
    },
    %{
      name: "settle",
      description:
        "Wait until the app is quiet (no queued events) and has drawn its last change.",
      args: %{"window" => @window}
    },
    %{
      name: "wait_for",
      description:
        "Wait until something matching query (as find) is laid out, or with gone until " <>
          "nothing is. Returns {query, found: [elements]}, or {query, gone: true}. A string " <>
          "query matches by case-insensitive substring (\"Saved\" finds \"changes saved\"): " <>
          "the reply's note says when none of the matches is exactly it; use a selector " <>
          "such as {\"text\": \"Saved\", \"exact\": true} to wait for the whole text.",
      args: %{
        "query" => Map.put(@target, "description", "String or selector object."),
        "gone" => %{"type" => "boolean"},
        "timeout" => @timeout,
        "window" => @window
      },
      required: ["query"]
    },
    %{
      name: "logs",
      description: "Recent Logger messages since a mark, at level or above.",
      args: %{
        "since" => %{"type" => "integer", "description" => "A mark from the mark command."},
        "level" => %{"type" => "string", "enum" => ~w(debug info notice warning error)}
      }
    },
    %{
      name: "mark",
      description: "A mark to read logs from (logs since), to see what one action logged.",
      args: %{}
    },
    %{
      name: "health",
      description:
        "Whether runtime, session and display are alive, their queues and memory, logged errors and " <>
          "warnings, and whether the display is in step; native: the native library loaded " <>
          "(variant, features, profile, source checkout, commit, path, built_at, and for a " <>
          "precompiled release its version, target, artifact and checksum).",
      args: %{}
    },
    %{
      name: "attest",
      description:
        "Whether every loaded module matches its compiled file (stale lists the rest).",
      args: %{}
    },
    %{
      name: "reload",
      description:
        "Recompile edited code (the app's project and its path dependencies, e.g. a GPUI " <>
          "checkout) into the running app and redraw; reports diagnostics and the modules " <>
          "reloaded. Native (Rust) changes can't be loaded into a running app: then nothing " <>
          "is compiled and it returns restart_required: true with what changed; restart the app.",
      args: %{}
    },
    %{
      name: "eval",
      description:
        "Evaluate Elixir in the app with `runtime` bound; returns the value. With timeout, " <>
          "code that hasn't returned in that many ms is stopped and the command fails " <>
          "saying so; without one it may run as long as it takes.",
      args: %{
        "code" => %{"type" => "string"},
        "timeout" => %{
          "type" => "integer",
          "description" => "Milliseconds to let the code run before stopping it (no limit)."
        }
      },
      required: ["code"]
    },
    %{
      name: "capabilities",
      description:
        "The commands, platform, whether screenshots and input work here, and whether the app " <>
          "is headless: its windows never on screen, and URLs and files it opens handed to " <>
          "nothing (see opened).",
      args: %{}
    },
    %{
      name: "trace_start",
      description:
        "Start recording a trace: from now until trace_stop, every command sent to this app " <>
          "is a step written to <dir>/trace.jsonl as it finishes (args, result or error, " <>
          "duration, verdict, warnings/errors logged), with screenshots before and after each " <>
          "action or assertion (development builds) and the aria snapshot after. Use it while " <>
          "exploring or reproducing a bug, then trace_stop for a viewer and a replayable " <>
          "flow.json. Returns {dir}. One trace at a time.",
      args: %{
        "path" => %{
          "type" => "string",
          "description" =>
            "Absolute directory to write the trace to (default: a new one under the user " <>
              "cache's gpui/traces)."
        },
        "name" => %{
          "type" => "string",
          "description" => "Name for the viewer and the flow (default: the directory's)."
        },
        "screenshots" => %{
          "type" => "boolean",
          "description" => "Capture before/after screenshots (default true)."
        },
        "video" => %{
          "type" => "boolean",
          "description" =>
            "Also record the window continuously (development builds; headless works) into " <>
              "<dir>/video.png, an animated PNG shown next to the steps in index.html."
        },
        "fps" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 30,
          "description" => "Video frames a second (default 10)."
        },
        "video_max_s" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" => "Stop recording video after this many seconds (default 120)."
        },
        "keep_eval" => %{
          "type" => "boolean",
          "description" =>
            "Keep the eval steps that succeeded in flow.json (default false: they are left " <>
              "out, and trace_stop's notes count them). Use it when an eval puts the test " <>
              "data in place that the steps after it need."
        },
        "stable_targets" => %{
          "type" => "boolean",
          "description" =>
            "Write a target by an id that looks generated (draft-9f3c..., a UUID) to " <>
              "flow.json as the element's role and name, text or their nth when the step " <>
              "ran (default false: kept as sent, and trace_stop's notes suggest that " <>
              "target). For an app whose ids change from run to run."
        },
        "cover" => %{
          "type" => "boolean",
          "description" =>
            "Also run the app's compiled modules under Erlang's :cover for the trace's " <>
              "coverage.json (slower)."
        }
      }
    },
    %{
      name: "trace_stop",
      description:
        "Stop the trace trace_start began and write index.html (a viewer to open in a " <>
          "browser: each step with its screenshots, args, result or error and logs) and " <>
          "flow.json (the actions, expects, waits and file_chooser answers that succeeded, " <>
          "replayable with run_flow or mix gpui.smoke; save it as a regression test). Returns " <>
          "{dir, steps, failed, screenshots, files, index, flow, notes}: notes say what the " <>
          "flow leaves out (eval steps, unless keep_eval) and which targets use ids that look " <>
          "generated, with a steadier target to use if they change between runs (used " <>
          "already with stable_targets); read them before saving it.",
      args: %{}
    },
    %{
      name: "record_start",
      description:
        "Record what a person does in the app's windows with the real mouse and keyboard as " <>
          "a flow, as a test recorder does: clicks, double and right clicks, drags, wheel " <>
          "turns, typing (one fill per input with the text it ended up showing), other keys " <>
          "(press), select choices (select_option), files dragged in (drop_files) and system " <>
          "file dialog answers (file_chooser, queued before the action that opened it). " <>
          "Targets are #id, else role and name, else text. Commands sent to this endpoint are " <>
          "not recorded. Needs a visible window (a headless app gets no real input). Returns " <>
          "{recording, path}. One recording at a time.",
      args: %{
        "path" => %{
          "type" => "string",
          "description" =>
            "Absolute path of the flow JSON to write; it is rewritten as the recording grows."
        },
        "name" => %{"type" => "string", "description" => "The flow's name (default recording)."},
        "window" => %{"type" => "integer", "description" => "Record only this window."},
        "stable_targets" => %{
          "type" => "boolean",
          "description" =>
            "Name an element whose id looks generated (draft-9f3c..., a UUID) by its role " <>
              "and name, text or their nth instead of the id (default false: ids first). " <>
              "For an app whose ids change from run to run."
        }
      }
    },
    %{
      name: "record_stop",
      description:
        "Stop the recording record_start began; writes its path once more. Returns {name, " <>
          "steps (how many), path, flow: {name, steps}}: replay the flow with run_flow or " <>
          "save it under the app's smoke/ for mix gpui.smoke.",
      args: %{}
    },
    %{
      name: "run_flow",
      description:
        ~s(Replay a flow: {"name": ..., "steps": [{"cmd": "fill", "args": {...}}, ...]} with ) <>
          "this protocol's commands and args (a trace's flow.json). Steps run in order and the " <>
          "run stops at the first that fails. Health is checked before and after: dead or " <>
          "restarted runtime processes or errors logged during the flow fail it. Returns " <>
          "{passed, steps, executed, failed: {index (from 1), cmd, args, error} or null, " <>
          "health: {checked, findings}, trace, duration_ms}; a failed flow is passed: false, " <>
          "not a command error.",
      args: %{
        "path" => %{"type" => "string", "description" => "Absolute path of a flow JSON file."},
        "steps" => %{
          "type" => "array",
          "items" => %{"type" => "object"},
          "description" => ~s(The steps inline instead of path: [{"cmd": ..., "args": {...}}].)
        },
        "name" => %{"type" => "string", "description" => "The flow's name, with inline steps."},
        "trace" => %{
          "type" => "string",
          "description" => "Absolute directory to record the replay into as a trace."
        },
        "screenshots" => %{
          "type" => "boolean",
          "description" => "With trace: capture screenshots (default true)."
        },
        "health" => %{
          "type" => "boolean",
          "description" => "Check the app's health around the flow (default true)."
        },
        "update_screenshots" => %{
          "type" => "boolean",
          "description" =>
            "Write screenshot expectations' captures as their baselines where they don't match."
        },
        "step_timeout" => %{
          "type" => "integer",
          "description" =>
            "Milliseconds a step may take (no limit); a step with a longer timeout of its " <>
              "own gets that plus 5000. A step still running then is stopped and the flow " <>
              "fails at it."
        },
        "secrets" => %{
          "type" => "object",
          "description" =>
            "Values for masked input placeholder steps, as {\"element-id\": \"value\"}. " <>
              "Replaying a flow with a secret step without its value raises an error naming the field."
        }
      }
    }
  ]

  @commands Enum.map(@specs, & &1.name)

  @doc """
  Every command: `name`, a `description` written for an agent, and `args`, a JSON-Schema
  object for its arguments. Development tools turn these into tools one to one.
  """
  @spec specs() :: [%{name: String.t(), description: String.t(), args: map()}]
  def specs do
    for spec <- @specs do
      %{
        name: spec.name,
        description: spec.description,
        args: %{
          "type" => "object",
          "properties" => spec.args,
          "required" => Map.get(spec, :required, []),
          "additionalProperties" => false
        }
      }
    end
  end

  @doc "The commands the endpoint serves."
  @spec commands() :: [String.t()]
  def commands, do: @commands

  @doc false
  # `context` is options from the caller rather than the request: where a trace keeps a
  # failed screenshot comparison's images (`results_dir`), a flow's update mode
  # (`update_screenshots`) and how long a flow's step may take (`step_timeout`, ms): the
  # command then runs in a process of its own, killed when the time is up, and this
  # raises saying so. A trace records that as the step's failure.
  def run(runtime, cmd, args, context \\ []) do
    if cmd not in @commands,
      do:
        raise(
          ArgumentError,
          "unknown command #{inspect(cmd)} (commands: #{Enum.join(@commands, ", ")})"
        )

    {limit, context} = Keyword.pop(context, :step_timeout)
    within_step(limit, fn -> command(runtime, cmd, args, opts(args) ++ context) end)
  end

  defp within_step(nil, run), do: run.()

  defp within_step(limit, run) do
    case Diagnostics.within(limit, run) do
      {:ok, result} -> result
      :timeout -> raise "the step didn't finish within #{limit} ms (step timeout); it was stopped"
    end
  end

  defp swipe_direction(direction) when direction in ~w(left right up down),
    do: String.to_existing_atom(direction)

  defp swipe_direction(other),
    do: raise(ArgumentError, "direction must be left, right, up or down, got: #{inspect(other)}")

  defp environment_scale(nil), do: nil
  defp environment_scale("system"), do: :system
  defp environment_scale(scale) when is_number(scale) and scale > 0, do: scale

  defp environment_scale(other),
    do:
      raise(
        ArgumentError,
        "scale must be a positive number or \"system\", got: #{inspect(other)}"
      )

  defp clock_action(args) do
    case Enum.filter(
           [:pause, :resume, :finish, :advance],
           &(args[Atom.to_string(&1)] not in [nil, false])
         ) do
      [] -> :status
      [:advance] -> {:advance, args["advance"]}
      [action] -> action
      actions -> raise ArgumentError, "clock takes one action, got: #{Enum.join(actions, ", ")}"
    end
  end

  defp clock_caret("hide"), do: :hide
  defp clock_caret("initial"), do: :initial

  defp clock_caret(other),
    do: raise(ArgumentError, "caret must be hide or initial, got: #{inspect(other)}")

  @option_keys ~w(window timeout force modifiers button click_count exact)

  defp opts(args) do
    for key <- @option_keys, Map.has_key?(args, key), value = args[key], value != nil do
      {String.to_existing_atom(key), value}
    end
  end

  defp command(_runtime, "specs", _args, _opts), do: specs()
  defp command(runtime, "windows", _args, _opts), do: Inspector.windows(runtime)
  defp command(runtime, "displays", _args, _opts), do: Inspector.displays(runtime)
  defp command(runtime, "layout", _args, opts), do: Inspector.layout(runtime, opts)

  defp command(runtime, "aria_snapshot", args, opts) do
    extra = for key <- ~w(within format)a, value = args[Atom.to_string(key)], do: {key, value}
    Inspector.aria_snapshot(runtime, extra ++ opts)
  end

  defp command(runtime, "tab_order", args, opts),
    do: Inspector.tab_order(runtime, given(args, ~w(max reverse)a) ++ opts)

  defp command(runtime, "a11y_audit", args, opts),
    do: Inspector.a11y_audit(runtime, given(args, ~w(rules exclude within pixels)a) ++ opts)

  defp command(runtime, "os_a11y", args, opts),
    do: Inspector.os_a11y(runtime, given(args, ~w(format)a) ++ opts)

  defp command(runtime, "announcements", args, opts),
    do: Inspector.announcements(runtime, given(args, ~w(since clear)a) ++ opts)

  defp command(runtime, "tree", args, opts),
    do: Inspector.tree(runtime, [all: args["all"] == true] ++ opts)

  defp command(runtime, "find", args, opts),
    do: Inspector.find(runtime, fetch!(args, "query"), opts)

  defp command(runtime, "at", args, opts),
    do: Inspector.at(runtime, {fetch!(args, "x"), fetch!(args, "y")}, opts)

  defp command(runtime, "dialogs", _args, opts), do: Inspector.dialogs(runtime, opts)
  defp command(runtime, "assigns", _args, opts), do: Inspector.assigns(runtime, opts)
  defp command(runtime, "events", args, _opts), do: Inspector.events(runtime, args["limit"] || 50)
  defp command(runtime, "screenshot", args, opts), do: screenshot(runtime, args, opts)

  defp command(runtime, "click", args, opts),
    do: Inspector.click(runtime, fetch!(args, "target"), given(args, [:option]) ++ opts)

  defp command(runtime, cmd, args, opts)
       when cmd in ~w(dblclick hover clear check uncheck focus scroll_to move down up),
       do: apply(Inspector, String.to_existing_atom(cmd), [runtime, fetch!(args, "target"), opts])

  defp command(runtime, "fill", args, opts),
    do: Inspector.fill(runtime, fetch!(args, "target"), fetch_text!(args, "fill"), opts)

  defp command(runtime, "select_option", args, opts),
    do: Inspector.select_option(runtime, fetch!(args, "target"), fetch!(args, "option"), opts)

  defp command(runtime, "press", args, opts) do
    if is_binary(args["secret"]) and not Map.has_key?(args, "key") do
      missing_secret!("press", args["secret"])
    end

    target = if args["target"], do: [target: args["target"]], else: []

    # `release: false` is an option too: keep false, drop only what wasn't given.
    held =
      for key <- ~w(hold repeat held release)a,
          value <- [Map.get(args, Atom.to_string(key))],
          value != nil,
          do: {key, value}

    Inspector.press(runtime, fetch!(args, "key"), target ++ held ++ opts)
  end

  defp command(runtime, "type", args, opts) do
    into = if args["into"], do: [into: args["into"]], else: []
    Inspector.type(runtime, fetch_text!(args, "type"), into ++ opts)
  end

  defp command(runtime, "compose", args, opts) do
    if is_binary(args["secret"]) and not Map.has_key?(args, "text") do
      missing_secret!("compose", args["secret"])
    end

    Inspector.compose(
      runtime,
      fetch!(args, "target"),
      args["text"],
      given(args, ~w(commit cancel dead_keys selection)a) ++ opts
    )
  end

  defp command(runtime, "blur", _args, opts), do: Inspector.blur(runtime, opts)

  defp command(runtime, "drag", args, opts) do
    steps = if args["steps"], do: [steps: args["steps"]], else: []
    Inspector.drag(runtime, fetch!(args, "from"), fetch!(args, "to"), steps ++ opts)
  end

  defp command(runtime, "drop_files", args, opts) do
    extra = for key <- ~w(steps cancel)a, value = args[Atom.to_string(key)], do: {key, value}
    Inspector.drop_files(runtime, fetch!(args, "target"), fetch!(args, "paths"), extra ++ opts)
  end

  defp command(runtime, "scroll", args, opts),
    do:
      Inspector.scroll(runtime, fetch!(args, "target"), {args["dx"] || 0, args["dy"] || 0}, opts)

  defp command(runtime, "pinch", args, opts),
    do:
      Inspector.pinch(
        runtime,
        fetch!(args, "target"),
        fetch!(args, "factor"),
        given(args, ~w(steps cancel)a) ++ opts
      )

  defp command(runtime, "swipe", args, opts),
    do:
      Inspector.swipe(
        runtime,
        fetch!(args, "target"),
        swipe_direction(fetch!(args, "direction")),
        given(args, ~w(distance steps)a) ++ opts
      )

  defp command(runtime, "long_press", args, opts),
    do:
      Inspector.long_press(
        runtime,
        fetch!(args, "target"),
        given(args, ~w(duration touch)a) ++ opts
      )

  defp command(runtime, "touch", args, opts) do
    by =
      case args["by"] do
        nil -> []
        [dx, dy] when is_number(dx) and is_number(dy) -> [by: {dx, dy}]
        other -> raise ArgumentError, "by must be [dx, dy] points, got: #{inspect(other)}"
      end

    Inspector.touch(runtime, fetch!(args, "target"), by ++ given(args, ~w(steps hold)a) ++ opts)
  end

  defp command(runtime, "resize", args, opts),
    do: Inspector.resize(runtime, {fetch!(args, "width"), fetch!(args, "height")}, opts)

  defp command(runtime, "minimize", _args, opts), do: Inspector.minimize(runtime, opts)
  defp command(runtime, "restore", _args, opts), do: Inspector.restore(runtime, opts)
  defp command(runtime, "maximize", _args, opts), do: Inspector.maximize(runtime, opts)
  defp command(runtime, "unmaximize", _args, opts), do: Inspector.unmaximize(runtime, opts)

  defp command(runtime, "fullscreen", args, opts),
    do: Inspector.fullscreen(runtime, args["exit"] != true, opts)

  defp command(runtime, "move_window", args, opts) do
    to =
      case {args["x"], args["y"]} do
        {nil, nil} -> nil
        {x, y} when is_number(x) and is_number(y) -> {x, y}
        other -> raise ArgumentError, "move_window needs both x and y, got: #{inspect(other)}"
      end

    Inspector.move_window(runtime, to, given(args, ~w(display)a) ++ opts)
  end

  defp command(runtime, "activate", _args, opts), do: Inspector.activate(runtime, opts)
  defp command(runtime, "close", _args, opts), do: Inspector.close(runtime, opts)
  defp command(runtime, "menus", _args, opts), do: Inspector.menus(runtime, opts)

  defp command(runtime, "menu", args, opts),
    do: Inspector.menu(runtime, fetch!(args, "path"), opts)

  defp command(runtime, "file_chooser", args, opts) do
    answer =
      cond do
        args["clear"] == true -> :clear
        args["cancel"] == true -> :cancel
        is_list(args["paths"]) -> args["paths"]
        true -> nil
      end

    Inspector.file_chooser(runtime, answer, opts)
  end

  defp command(runtime, "opened", args, _opts),
    do: Inspector.opened(runtime, clear: args["clear"] == true)

  defp command(runtime, "stub", args, _opts), do: stub_command(runtime, args)

  defp command(runtime, "stubs", args, _opts),
    do: Inspector.stubs(runtime, given(args, ~w(name clear)a))

  defp command(runtime, "ui_scale", args, _opts),
    do: Inspector.ui_scale(runtime, environment_scale(args["scale"]))

  defp command(runtime, "text_scale", args, _opts),
    do: Inspector.text_scale(runtime, environment_scale(args["scale"]))

  defp command(runtime, "display_scale", args, opts),
    do: Inspector.display_scale(runtime, environment_scale(args["scale"]), opts)

  defp command(runtime, "appearance", args, _opts) do
    mode =
      case args["mode"] do
        nil -> nil
        mode when mode in ~w(light dark system) -> String.to_existing_atom(mode)
        other -> raise ArgumentError, "mode must be light, dark or system, got: #{inspect(other)}"
      end

    Inspector.appearance(runtime, mode)
  end

  defp command(runtime, "clipboard", args, _opts) do
    cond do
      args["clear"] == true -> Inspector.clipboard(runtime, :clear)
      is_binary(args["set"]) -> Inspector.clipboard(runtime, {:set, args["set"]})
      true -> Inspector.clipboard(runtime, :get)
    end
  end

  defp command(runtime, "clock", args, _opts) do
    caret_opts = if caret = args["caret"], do: [caret: clock_caret(caret)], else: []

    case Inspector.clock(runtime, clock_action(args), caret_opts) do
      {:error, :unsupported} -> raise ArgumentError, "this display has no animation clock"
      status -> status
    end
  end

  defp command(runtime, "perf", args, opts),
    do: Inspector.perf(runtime, given(args, ~w(since mark slow_ms gc)a) ++ opts)

  defp command(runtime, "coverage", args, _opts) do
    path = if args["path"], do: [path: args["path"]], else: []

    cond do
      args["start"] not in [nil, false] ->
        Coverage.start(runtime, name: args["start"], cover: args["cover"] == true)

      args["stop"] not in [nil, false] ->
        Coverage.stop(runtime, args["stop"], path)

      true ->
        Coverage.report(runtime, args["since"] || "default", path)
    end
  end

  defp command(runtime, "expect", args, opts) do
    if is_binary(args["secret"]) and not Map.has_key?(args, "value") do
      missing_secret!("expect", args["secret"])
    end

    assertion = Map.drop(args, ~w(target window timeout force modifiers button click_count))
    Inspector.expect(runtime, args["target"], assertion, opts)
  end

  defp command(runtime, "settle", _args, opts), do: Inspector.settle(runtime, opts)

  defp command(runtime, "wait_for", args, opts) do
    gone = if args["gone"] == true, do: [gone: true], else: []
    Inspector.wait_for(runtime, fetch!(args, "query"), gone ++ opts)
  end

  defp command(_runtime, "logs", args, _opts) do
    level = String.to_existing_atom(args["level"] || "debug")
    GPUI.Inspector.Log.since(args["since"] || 0, level)
  end

  defp command(_runtime, "mark", _args, _opts), do: %{mark: GPUI.Inspector.Log.mark()}
  defp command(runtime, "health", _args, _opts), do: Diagnostics.health(runtime)
  defp command(_runtime, "attest", _args, _opts), do: Diagnostics.attest()
  defp command(runtime, "reload", _args, _opts), do: Diagnostics.reload(runtime)

  defp command(runtime, "eval", args, opts),
    do: Diagnostics.eval(runtime, fetch!(args, "code"), Keyword.get(opts, :timeout, :infinity))

  defp command(runtime, "capabilities", _args, _opts), do: Diagnostics.capabilities(runtime)

  defp command(_runtime, cmd, _args, _opts) when cmd in ~w(trace_start trace_stop),
    do:
      raise(
        ArgumentError,
        "#{cmd} is the endpoint's; from Elixir use GPUI.Inspector.Trace.start/2 and stop/1"
      )

  defp command(_runtime, cmd, _args, _opts) when cmd in ~w(record_start record_stop),
    do:
      raise(
        ArgumentError,
        "#{cmd} is the endpoint's; from Elixir use GPUI.Inspector.record_start/2 and record_stop/1"
      )

  defp command(runtime, "run_flow", args, _opts) do
    loaded =
      case args do
        %{"steps" => steps} when is_list(steps) -> Flow.parse(steps, args["name"] || "flow")
        %{"path" => path} when is_binary(path) -> Flow.load(path)
        _neither -> {:error, "run_flow needs path or steps"}
      end

    case loaded do
      {:ok, flow} ->
        Flow.run(runtime, flow,
          health: args["health"] != false,
          trace: args["trace"],
          screenshots: args["screenshots"] != false,
          update_screenshots: args["update_screenshots"] == true,
          step_timeout: args["step_timeout"],
          secrets: args["secrets"] || %{}
        )

      {:error, message} ->
        raise ArgumentError, message
    end
  end

  # A screenshot's base64 PNG is the reply's payload, not a blob to elide.
  defp reply("screenshot", %{png: png} = shot),
    do: shot |> Map.delete(:png) |> jsonable() |> Map.put(:png, png)

  # An accessibility outline is text an agent reads whole, however long.
  defp reply("aria_snapshot", %{snapshot: snapshot}), do: %{snapshot: snapshot}

  defp reply("os_a11y", %{snapshot: snapshot} = report),
    do: report |> Map.delete(:snapshot) |> jsonable() |> Map.put(:snapshot, snapshot)

  defp reply(_cmd, result), do: jsonable(result)

  # Without a path the PNG travels in the reply, base64-encoded.
  defp screenshot(runtime, args, opts) do
    target = if args["target"], do: [target: args["target"]], else: []

    case Inspector.screenshot(runtime, args["path"], target ++ opts) do
      %{png: png} = shot -> %{shot | png: Base.encode64(png)}
      written -> written
    end
  end

  # The options among `keys` the request gives (non-null).
  defp given(args, keys) do
    for key <- keys, value = args[Atom.to_string(key)], value != nil, do: {key, value}
  end

  defp fetch!(args, key) do
    case Map.fetch(args, key) do
      {:ok, value} when value != nil -> value
      _missing -> raise ArgumentError, "#{key} is required"
    end
  end

  defp fetch_text!(args, cmd) do
    cond do
      is_binary(args["text"]) -> args["text"]
      is_binary(args["secret"]) -> missing_secret!(cmd, args["secret"])
      true -> fetch!(args, "text")
    end
  end

  defp missing_secret!(cmd, key) do
    raise ArgumentError,
          "#{cmd} needs a secret for masked field #{inspect(key)}; " <>
            "pass secrets: %{#{inspect(key)} => value} when replaying the flow"
  end

  defp stub_command(runtime, args) do
    case GPUI.Stub.parse_command(args) do
      {:ok, :reset_all} ->
        Inspector.stub(runtime, reset: true)

      {:ok, {:reset, name}} ->
        Inspector.stub(runtime, name, reset: true)

      {:ok, {:with, name, value}} ->
        Inspector.stub(runtime, name, with: value)

      {:ok, {:emit, name, event, emit_args}} ->
        Inspector.stub(runtime, name, emit: event, args: emit_args)

      {:error, message} ->
        raise ArgumentError, message
    end
  end

  @calendar_types [DateTime, NaiveDateTime, Date, Time]

  @doc false
  def jsonable(%MapSet{} = set), do: Enum.map(set, &jsonable/1)
  # Dates and times as ISO 8601, as JSON writes them, not as their struct fields.
  def jsonable(%type{} = value) when type in @calendar_types, do: type.to_iso8601(value)
  def jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()
  def jsonable(map) when is_map(map), do: Map.new(map, fn {k, v} -> {key(k), jsonable(v)} end)
  def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  def jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()

  def jsonable(value)
      when is_pid(value) or is_reference(value) or is_function(value) or is_port(value),
      do: inspect(value)

  def jsonable(text) when is_binary(text) do
    if String.valid?(text) and byte_size(text) <= 4_096,
      do: text,
      else: "<#{byte_size(text)} bytes>"
  end

  def jsonable(value), do: value

  defp key(k) when is_atom(k) or is_binary(k) or is_number(k), do: k
  defp key(k), do: inspect(k)

  @doc false
  # JSON as replies are written: floats in decimal notation (`2000.0`, not `2.0e3`).
  @spec encode!(term()) :: String.t()
  def encode!(term), do: JSON.encode!(term, &encode_value/2)

  defp encode_value(float, _encoder) when is_float(float), do: float_json(float)
  defp encode_value(term, encoder), do: JSON.protocol_encode(term, encoder)

  @doc false
  # The shortest text that reads back as `float`, in decimal notation: Erlang's shortest
  # form, with an exponent moved into the digits (`2.0e3` is `2000.0`, `1.5e-7`
  # `0.00000015`). Exponents beyond ±20 stay, as no one reads those digits.
  @spec float_json(float()) :: String.t()
  def float_json(float) when is_float(float) do
    short = Float.to_string(float)

    with [mantissa, exponent] <- String.split(short, "e"),
         exponent = String.to_integer(exponent),
         true <- abs(exponent) <= 20 do
      {sign, mantissa} = String.split_at(mantissa, if(float < 0, do: 1, else: 0))
      IO.iodata_to_binary([sign | decimal(mantissa, exponent)])
    else
      _plain_or_huge -> short
    end
  end

  # The digits of `mantissa` (unsigned) times ten to `exponent`, as `[whole, ".", fraction]`.
  defp decimal(mantissa, exponent) do
    [whole, fraction] = String.split(mantissa, ".")
    digits = whole <> fraction
    point = byte_size(whole) + exponent
    padded = digits <> String.duplicate("0", max(point - byte_size(digits), 0))

    {whole, fraction} =
      if point <= 0,
        do: {"0", String.duplicate("0", -point) <> digits},
        else: String.split_at(padded, point)

    whole = String.trim_leading(whole, "0")
    fraction = String.trim_trailing(fraction, "0")
    [if(whole == "", do: "0", else: whole), ".", if(fraction == "", do: "0", else: fraction)]
  end
end
