defmodule GPUI.Inspector.Coverage do
  @moduledoc """
  What a run exercised, and what it never touched: for `mix gpui.smoke`,
  `mix gpui.monkey`, traces and an agent exploring an app by hand (the endpoint's
  `coverage` command).

  A collection starts at a point (`start/2`) and from then on reads every tree the
  runtime renders and every event its views handle (the runtime's updates, as a
  subscriber). Its report (`report/3`, `stop/3`), per window root view module:

    * `events` — each `phx-*` event the view binds (`bindings`: the attributes without
      `phx-`, `command` for a window command), where its templates bind it by name
      (`locations`, each a `file` and `line`; see `GPUI.Template.bindings/1`), whether a
      rendered tree bound it (`rendered`), how many elements bound it and how many times
      it was `handled` (by type, with `errors`, the times its handler raised);
    * `never_handled` — bound events never handled: the handlers the run never reached,
      each its `event`, `bindings`, `rendered`, the `file` and `line` it is first bound
      at and all its `locations` (none for a name built at runtime);
    * `elements` / `never_acted` — the elements carrying a handler (tag, `id`, label or
      text, `events` and a `target` to act on when it has an id), and those none of whose
      events was handled;
    * `handled_unbound` — events handled that no template bound (sent by code, or bound
      by a tree that changed between renders);

  and `never_rendered`: the application's view modules (`use GPUI.View`) that were never
  a window's root. `summary` counts them and `summary_line` says it in one line. A view
  keeps at most 1000 distinct elements and as many bound event names (an element
  without an `id` whose text changes is a new one each time); `capped: true` says it
  left some out.

  A view binds the events of the trees its windows rendered and those its templates
  name: an event bound only in a branch that never rendered is never handled too.

  Events are matched by name within a view: elements that bind the same event name count
  as acted on together. Bindings a layout fires by itself (`phx-bounds-change`,
  `phx-viewport-change`, `phx-geometry-change`, `phx-range-geometry-change`,
  `phx-range`, `phx-hit-test`) are listed with `observer: true` and never count as
  untouched.

  With `cover: true` the application's compiled modules are also covered with Erlang's
  `:cover`: `cover.modules` gives each module's executable lines, how many ran since the
  collection started, the line numbers that never did and the functions never called.
  It is for development runs. A module is cover-compiled the first time a collection
  asks and runs instrumented (slower) until the VM stops: unloading it would kill the
  processes running or waiting in it, so neither stopping a collection nor anything else
  here stops `:cover`. Collections with cover run side by side, each counting from its
  own start, and a `:cover` already running (`mix test --cover`) is used with its counts
  left as they are. Modules without a compiled file (defined in a script), and modules
  whose previous version some process may still run (old code, after a reload), aren't
  covered.

  Reports are JSON-ready maps with string keys; `merge/1` combines several (parallel
  instances of one app).
  """

  alias GPUI.Inspector.Coverage.{Collector, Cover}

  @observers ~w(bounds-change viewport-change geometry-change range-geometry-change range
                hit-test)
  @libraries [:gpui, :gpui_components, :gpui_dev, :gpui_native]
  @text_limit 80
  @line_items 6
  @view_limit 1_000

  @typedoc "A collection's running state (`new/3`, `observe/3`)."
  @type t :: map()

  @typedoc "A report: a JSON-ready map with string keys."
  @type report :: %{String.t() => term()}

  ## Collecting from a runtime

  @doc """
  Starts collection `name` (default `"default"`) on `runtime`, replacing one of that
  name. What the windows show now counts as rendered. Options:

    * `:name` — the collection's name;
    * `:cover` — also cover the application's modules with `:cover`;
    * `:owner` — a process: the collection ends when it exits, and outlives the
      runtime until then (a trace's); without one it ends with the runtime;
    * `:views` — the view modules the app has, for `never_rendered` (default: found
      from the application's modules and the loaded ones).

  Returns `%{name:, cover:}`, `cover` the modules cover-compiled (or why none were);
  raises `ArgumentError` when it can't start.
  """
  @spec start(GenServer.server(), keyword()) :: map()
  def start(runtime, opts \\ []) do
    name = name!(Keyword.get(opts, :name, "default"))
    pid = GenServer.whereis(runtime) || raise ArgumentError, "no runtime #{inspect(runtime)}"
    application = application(pid)

    meta = %{
      application: application,
      views: opts[:views] && Enum.map(opts[:views], &module_name/1),
      cover: if(opts[:cover], do: cover_modules(application))
    }

    case Collector.start(pid, name, opts[:owner], meta) do
      {:ok, cover} -> %{name: name, cover: cover_started(cover)}
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc """
  The report of collection `name` (default `"default"`) so far. `path:` also writes it
  there as JSON. Raises `ArgumentError` when there is no such collection.
  """
  @spec report(GenServer.server(), String.t(), keyword()) :: report()
  def report(runtime, name \\ "default", opts \\ []) do
    name = name!(name)

    runtime
    |> pid!()
    |> Collector.get(name)
    |> collection!(name)
    |> finish_report(opts)
  end

  @doc """
  Ends collection `name` (default `"default"`) and returns its report (`path:` also writes
  it there). Its `:cover` modules stay cover-compiled (see the module doc). Raises
  `ArgumentError` when there is no such collection.
  """
  @spec stop(GenServer.server(), String.t(), keyword()) :: report()
  def stop(runtime, name \\ "default", opts \\ []) do
    name = name!(name)

    runtime
    |> pid!()
    |> Collector.drop(name)
    |> collection!(name)
    |> finish_report(opts)
  end

  defp finish_report(acc, opts) do
    report =
      build(acc,
        views: acc.meta.views || view_modules(acc.meta.application),
        cover: acc.cover_analysis
      )

    if path = opts[:path], do: write!(path, report)
    report
  end

  @doc "Writes `report` as JSON to `path` (directories created)."
  @spec write!(Path.t(), report()) :: :ok
  def write!(path, report) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, [JSON.encode!(report), "\n"])
  end

  defp cover_started(%{modules: [], skipped: skipped}),
    do: %{
      modules: 0,
      skipped: skipped,
      note: "no compiled application modules to cover (views defined in a script?)"
    }

  defp cover_started(%{modules: modules, skipped: skipped}),
    do: %{modules: length(modules), skipped: skipped}

  defp cover_started(nil), do: false

  defp pid!(runtime) do
    case GenServer.whereis(runtime) do
      pid when is_pid(pid) -> pid
      # A runtime that stopped: its owned collections are kept under the pid.
      nil when is_pid(runtime) -> runtime
      nil -> raise ArgumentError, "no runtime #{inspect(runtime)}"
    end
  end

  defp collection!(nil, name),
    do:
      raise(
        ArgumentError,
        "no coverage collection #{inspect(name)}: start one first " <>
          ~s[(coverage {"start": #{inspect(name)}}, mix gpui.inspect coverage start ] <>
          "#{name}, or GPUI.Inspector.Coverage.start/2)"
      )

  defp collection!(acc, _name), do: acc

  defp name!(true), do: "default"
  defp name!(name) when is_binary(name) and name != "", do: name

  defp name!(other),
    do: raise(ArgumentError, "a coverage name is a non-empty string, got: #{inspect(other)}")

  defp application(runtime) do
    GPUI.Runtime.info(runtime).application
  catch
    :exit, _reason -> nil
  end

  ## The application's modules

  @doc """
  The view modules (`use GPUI.View`) of the application whose `GPUI.Application` module
  is `application` (the modules of its OTP application, `nil` for none) and those loaded
  now, leaving out GPUI's own. As module names (`"MyApp.MainView"`), sorted.
  """
  @spec view_modules(module() | nil) :: [String.t()]
  def view_modules(application) do
    (app_modules(application) ++ Enum.map(:code.all_loaded(), &elem(&1, 0)))
    |> Enum.uniq()
    |> Enum.filter(&view?/1)
    |> Enum.reject(&library?/1)
    |> Enum.map(&module_name/1)
    |> Enum.sort()
  end

  defp app_modules(nil), do: []

  defp app_modules(application) do
    case Application.get_application(application) do
      nil -> []
      otp_app -> Application.spec(otp_app, :modules) || []
    end
  end

  defp view?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :render, 1) and
      GPUI.View in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))
  end

  defp library?(module), do: Application.get_application(module) in @libraries

  # The application's own modules (`Cover` keeps those with a compiled file).
  defp cover_modules(application),
    do: app_modules(application) |> Enum.reject(&library?/1) |> Enum.sort()

  defp module_name(module) when is_atom(module), do: inspect(module)
  defp module_name(module) when is_binary(module), do: module

  ## The computation

  @doc """
  A new collection named `name` that has seen `snapshot` (a `GPUI.Snapshot`, or its
  windows): what it shows counts as rendered. `meta` is kept as it is.
  """
  @spec new(String.t(), map() | [map()], map()) :: t()
  def new(name, snapshot, meta \\ %{}) do
    acc = %{
      name: name,
      started_at: DateTime.utc_now() |> DateTime.truncate(:millisecond),
      started_ms: System.monotonic_time(:millisecond),
      ended: nil,
      windows: %{},
      views: %{},
      meta: meta
    }

    observe(acc, [], scan(snapshot))
  end

  @doc """
  What a snapshot's windows show, for `observe/3`: each window's id, title, root view
  module and the handlers its tree and commands bind. Read once per update and applied to
  every collection.
  """
  @spec scan(map() | [map()]) :: [map()]
  def scan(%{windows: windows}), do: scan(windows)

  def scan(windows) when is_list(windows) do
    for %{id: id, root: %{module: module, tree: tree}} = window <- windows do
      {elements, bound} = walk(tree, {[], []})

      commands =
        for command <- Map.get(window, :commands, []),
            id = command_id(command),
            is_binary(id),
            do: {id, "command"}

      %{
        id: id,
        title: Map.get(window, :title),
        module: module_name(module),
        elements: Enum.uniq(elements),
        bound: Enum.uniq(commands ++ bound)
      }
    end
  end

  defp command_id({id, _shortcut, _window, _repeat}), do: id
  defp command_id(%{id: id}), do: id
  defp command_id(_other), do: nil

  defp walk(%{type: type, attrs: attrs, children: children} = node, acc) do
    acc = Enum.reduce(children, acc, &walk/2)
    events = events(attrs)

    if events == [] do
      acc
    else
      {elements, bound} = acc
      inputs = for {attr, event} <- events, attr not in @observers, into: %{}, do: {attr, event}
      bound = Enum.map(events, fn {attr, event} -> {event, attr} end) ++ bound

      if inputs == %{},
        do: {elements, bound},
        else: {[element(type, attrs, node, inputs) | elements], bound}
    end
  end

  defp walk(_text, acc), do: acc

  defp events(attrs) when is_map(attrs) do
    for {key, value} <- attrs,
        is_binary(value) and value != "",
        name = to_string(key),
        String.starts_with?(name, "phx-"),
        do: {String.replace_prefix(name, "phx-", ""), value}
  end

  defp events(_attrs), do: []

  defp element(type, attrs, node, events) do
    id = attrs[:id]
    id = if is_nil(id), do: nil, else: to_string(id)
    label = attrs[:accessibility_label] || attrs[:label] || attrs[:title]

    %{
      "tag" => to_string(type),
      "id" => id,
      "label" => if(is_binary(label), do: label),
      "text" => if(!is_binary(label), do: text(node)),
      "events" => events
    }
  end

  # The text inside an element, read only as far as the report shows it.
  defp text(node) do
    {texts, _left} = texts(node, {[], @text_limit})

    case texts |> Enum.reverse() |> Enum.join(" ") |> String.trim() do
      "" -> nil
      text -> String.slice(text, 0, @text_limit)
    end
  end

  defp texts(_node, {_texts, left} = acc) when left <= 0, do: acc

  defp texts(text, {texts, left}) when is_binary(text),
    do: {[text | texts], left - byte_size(text)}

  defp texts(%{children: children}, acc), do: Enum.reduce(children, acc, &texts/2)
  defp texts(_other, acc), do: acc

  # One element across renders: by its id when it has one (its text may change), else by
  # what it shows.
  defp element_key(%{"id" => id} = element) when is_binary(id),
    do: {element["tag"], id, element["events"]}

  defp element_key(element),
    do: {element["tag"], element["label"], element["text"], element["events"]}

  @doc """
  The collection after an update: `events` handled (each with `window_id`, `type`,
  `event` and `error` when its handler raised) and `scanned`, what the windows show after
  them (`scan/1`). An event goes to the view of its window's root as it was before the
  update (a window the event opened: as it is after).
  """
  @spec observe(t(), [map()], [map()]) :: t()
  def observe(acc, events, scanned) do
    before = acc.windows
    windows = Enum.reduce(scanned, before, &Map.put(&2, &1.id, &1.module))
    acc = Enum.reduce(scanned, %{acc | windows: windows}, &rendered/2)

    Enum.reduce(events, acc, fn
      %{event: event, window_id: id} = handled, acc when is_binary(event) ->
        case Map.get(before, id) || Map.get(windows, id) do
          nil -> acc
          module -> handle(acc, module, event, handled)
        end

      _unrouted, acc ->
        acc
    end)
  end

  defp rendered(window, acc) do
    update_view(acc, window.module, fn view ->
      {elements, capped} =
        Enum.reduce(window.elements, {view.elements, view.capped}, fn element, kept ->
          keep(kept, element_key(element), &Map.put_new(&1, &2, element))
        end)

      {bound, capped} =
        Enum.reduce(window.bound, {view.bound, capped}, fn {event, attr}, kept ->
          keep(
            kept,
            event,
            &Map.update(&1, &2, MapSet.new([attr]), fn s -> MapSet.put(s, attr) end)
          )
        end)

      %{
        view
        | windows: Map.put(view.windows, window.id, window.title),
          elements: elements,
          bound: bound,
          capped: capped
      }
    end)
  end

  # `put` puts `key` in `map` when it is there already or the view's limit leaves room;
  # else the view is `capped`.
  defp keep({map, capped}, key, put) do
    if is_map_key(map, key) or map_size(map) < @view_limit,
      do: {put.(map, key), capped},
      else: {map, true}
  end

  defp handle(acc, module, event, handled) do
    type = handled |> Map.get(:type) |> to_string()
    error = if Map.has_key?(handled, :error), do: 1, else: 0

    update_view(acc, module, fn view ->
      counts =
        Map.update(
          view.handled,
          event,
          %{count: 1, types: MapSet.new([type]), errors: error},
          &%{
            &1
            | count: &1.count + 1,
              types: MapSet.put(&1.types, type),
              errors: &1.errors + error
          }
        )

      %{view | handled: counts}
    end)
  end

  defp update_view(acc, module, fun) do
    view =
      Map.get(acc.views, module, %{
        windows: %{},
        elements: %{},
        bound: %{},
        handled: %{},
        capped: false
      })

    %{acc | views: Map.put(acc.views, module, fun.(view))}
  end

  @doc """
  The report of a collection (see the module doc). Options: `:views` — the app's view
  modules, for `never_rendered`; `:cover` — the `:cover` analysis of the covered
  modules.
  """
  @spec build(t(), keyword()) :: report()
  def build(acc, opts) do
    views =
      for {module, view} <- Enum.sort(acc.views) do
        static = template_bindings(module)

        bound =
          Enum.reduce(static, view.bound, fn %{attr: name, event: event}, bound ->
            attr = String.replace_prefix(name, "phx-", "")
            Map.update(bound, event, MapSet.new([attr]), &MapSet.put(&1, attr))
          end)

        locations = Enum.group_by(static, & &1.event, &%{"file" => &1.file, "line" => &1.line})
        names = Enum.uniq(Map.keys(bound) ++ Map.keys(view.handled))

        %{
          "module" => module,
          "windows" =>
            for({id, title} <- Enum.sort(view.windows), do: %{"id" => id, "title" => title}),
          "events" =>
            for name <- Enum.sort(names) do
              handled = Map.get(view.handled, name, %{count: 0, types: [], errors: 0})

              %{
                "event" => name,
                "bindings" => bound |> Map.get(name, []) |> Enum.sort(),
                "locations" => locations |> Map.get(name, []) |> Enum.uniq(),
                "rendered" => Map.has_key?(view.bound, name),
                "handled" => handled.count,
                "types" => Enum.sort(handled.types),
                "errors" => handled.errors
              }
            end,
          "elements" => Map.values(view.elements),
          "capped" => view.capped
        }
      end

    finish(%{
      "name" => acc.name,
      "started_at" => DateTime.to_iso8601(acc.started_at),
      "elapsed_ms" => System.monotonic_time(:millisecond) - acc.started_ms,
      "ended" => acc.ended,
      "instances" => 1,
      "views" => views,
      "known_views" => Enum.map(opts[:views] || [], &module_name/1),
      "cover" => opts[:cover] && %{"modules" => opts[:cover]}
    })
  end

  # The literal bindings of a view module's templates, when it is loaded here.
  defp template_bindings(module) do
    GPUI.Template.bindings(String.to_existing_atom("Elixir." <> module))
  rescue
    ArgumentError -> []
  end

  @doc """
  Combines reports of the same app (from parallel instances, or runs one after another)
  into one: bindings and elements together, handled counts added up, lines that ran in
  any of them covered.
  """
  @spec merge([report()]) :: report() | nil
  def merge([]), do: nil

  def merge([first | _] = reports) do
    views =
      reports
      |> Enum.flat_map(& &1["views"])
      |> Enum.group_by(& &1["module"])
      |> Enum.sort()
      |> Enum.map(fn {module, views} -> merge_view(module, views) end)

    covers = for %{"cover" => %{"modules" => modules}} <- reports, do: modules

    finish(%{
      "name" => first["name"],
      "started_at" => reports |> Enum.map(& &1["started_at"]) |> Enum.min(),
      "elapsed_ms" => reports |> Enum.map(& &1["elapsed_ms"]) |> Enum.max(),
      "ended" => nil,
      "instances" => Enum.sum_by(reports, &(&1["instances"] || 1)),
      "views" => views,
      "known_views" => reports |> Enum.flat_map(&(&1["known_views"] || [])) |> Enum.uniq(),
      "cover" => if(covers != [], do: %{"modules" => merge_cover(covers)})
    })
  end

  defp merge_view(module, views) do
    events =
      views
      |> Enum.flat_map(& &1["events"])
      |> Enum.group_by(& &1["event"])
      |> Enum.sort()
      |> Enum.map(fn {name, events} ->
        %{
          "event" => name,
          "bindings" => events |> Enum.flat_map(& &1["bindings"]) |> Enum.uniq() |> Enum.sort(),
          "locations" =>
            events
            |> Enum.flat_map(&(&1["locations"] || []))
            |> Enum.uniq()
            |> Enum.sort_by(&{&1["file"], &1["line"]}),
          "rendered" => Enum.any?(events, &rendered?/1),
          "handled" => Enum.sum_by(events, & &1["handled"]),
          "types" => events |> Enum.flat_map(& &1["types"]) |> Enum.uniq() |> Enum.sort(),
          "errors" => Enum.sum_by(events, & &1["errors"])
        }
      end)

    %{
      "module" => module,
      "windows" => views |> Enum.flat_map(& &1["windows"]) |> Enum.uniq(),
      "capped" => Enum.any?(views, & &1["capped"]),
      "events" => events,
      "elements" =>
        views
        |> Enum.flat_map(& &1["elements"])
        |> Enum.map(&Map.take(&1, ~w(tag id label text events)))
        |> Enum.uniq_by(&element_key/1)
    }
  end

  # A report from before binding locations (#86) has no `locations` or `rendered`: every
  # binding it lists came from a rendered tree.
  defp rendered?(%{"rendered" => rendered}), do: rendered == true
  defp rendered?(event), do: event["bindings"] != []

  defp merge_cover(covers) do
    covers
    |> List.flatten()
    |> Enum.group_by(& &1["module"])
    |> Enum.sort()
    |> Enum.map(fn {module, [first | _] = entries} ->
      uncovered =
        entries
        |> Enum.map(&MapSet.new(&1["uncovered_lines"]))
        |> Enum.reduce(&MapSet.intersection/2)
        |> Enum.sort()

      never =
        entries
        |> Enum.map(&MapSet.new(&1["functions_never_called"]))
        |> Enum.reduce(&MapSet.intersection/2)
        |> Enum.sort()

      Cover.module_report(module, first["lines"], uncovered, never)
    end)
  end

  # What follows from the collected facts: what was never handled, never acted on and
  # never rendered, the counts and the line. Runs again on merged reports.
  defp finish(report) do
    views = Enum.map(report["views"], &finish_view/1)
    rendered = Enum.map(views, & &1["module"])
    known = Enum.uniq(report["known_views"] ++ rendered)
    never_rendered = Enum.sort(known -- rendered)
    cover = report["cover"] && Cover.totals(report["cover"])

    report
    |> Map.merge(%{
      "views" => views,
      "never_rendered" => never_rendered,
      "cover" => cover
    })
    |> then(&Map.put(&1, "summary", summary(&1, known)))
    |> then(&Map.put(&1, "summary_line", summary_line(&1)))
  end

  defp finish_view(view) do
    handled =
      for %{"handled" => n, "event" => name} <- view["events"],
          n > 0,
          into: MapSet.new(),
          do: name

    elements =
      view["elements"]
      |> Enum.map(fn element ->
        Map.merge(element, %{
          "acted" =>
            Enum.any?(element["events"], fn {_attr, event} -> MapSet.member?(handled, event) end),
          "target" => element["id"] && "#" <> element["id"]
        })
      end)
      |> Enum.sort_by(&{&1["id"] || "", &1["tag"], &1["label"] || &1["text"] || ""})

    counts =
      elements
      |> Enum.flat_map(&Enum.uniq(Map.values(&1["events"])))
      |> Enum.frequencies()

    events =
      Enum.map(view["events"], fn event ->
        observer = event["bindings"] != [] and Enum.all?(event["bindings"], &(&1 in @observers))

        Map.merge(event, %{
          "observer" => observer,
          "elements" => Map.get(counts, event["event"], 0)
        })
      end)

    Map.merge(view, %{
      "events" => events,
      "elements" => elements,
      "never_handled" =>
        for(
          %{"bindings" => [_ | _], "observer" => false, "handled" => 0} = event <- events,
          do: never_handled(event)
        ),
      "handled_unbound" =>
        for(
          %{"bindings" => [], "event" => name} = event <- events,
          event["handled"] > 0,
          do: name
        ),
      "never_acted" => Enum.reject(elements, & &1["acted"])
    })
  end

  defp never_handled(event) do
    first = List.first(event["locations"], %{})

    event
    |> Map.take(~w(event bindings rendered locations))
    |> Map.merge(%{"file" => first["file"], "line" => first["line"]})
  end

  defp summary(report, known) do
    views = report["views"]

    bound =
      for view <- views,
          %{"bindings" => [_ | _], "observer" => false} = e <- view["events"],
          do: e

    elements = Enum.flat_map(views, & &1["elements"])

    %{
      "views" => %{
        "rendered" => length(views),
        "known" => length(known),
        "never_rendered" => length(report["never_rendered"])
      },
      "events" => %{
        "bound" => length(bound),
        "handled" => Enum.count(bound, &(&1["handled"] > 0)),
        "never_handled" => Enum.count(bound, &(&1["handled"] == 0))
      },
      "elements" => %{
        "with_handlers" => length(elements),
        "acted" => Enum.count(elements, & &1["acted"]),
        "never_acted" => Enum.count(elements, &(!&1["acted"]))
      }
    }
  end

  @doc "The report in one line, for a run's output."
  @spec summary_line(report()) :: String.t()
  def summary_line(%{"summary" => summary} = report) do
    %{"views" => views, "events" => events, "elements" => elements} = summary
    several? = match?([_, _ | _], report["views"])

    never_handled =
      for view <- report["views"], %{"event" => name} = entry <- view["never_handled"] do
        cond do
          entry["file"] -> "#{name} (#{entry["file"]}:#{entry["line"]})"
          several? -> "#{name} (#{short(view["module"])})"
          true -> name
        end
      end

    counts =
      "Coverage: #{views["rendered"]}/#{views["known"]} views rendered, " <>
        "#{events["handled"]}/#{events["bound"]} bound events handled, " <>
        "#{elements["acted"]}/#{elements["with_handlers"]} elements with handlers acted on"

    [counts]
    |> Kernel.++(listed("never handled", never_handled))
    |> Kernel.++(listed("never rendered", Enum.map(report["never_rendered"], &short/1)))
    |> Kernel.++(cover_part(report["cover"]))
    |> Enum.join("; ")
  end

  defp listed(_what, []), do: []

  defp listed(what, items) do
    {shown, rest} = Enum.split(items, @line_items)
    more = if rest == [], do: "", else: " and #{length(rest)} more"
    ["#{what}: #{Enum.join(shown, ", ")}#{more}"]
  end

  defp cover_part(%{"total" => %{"lines" => lines, "covered" => covered, "percent" => percent}})
       when lines > 0,
       do: ["lines #{covered}/#{lines} (#{percent}%) ran (:cover)"]

  defp cover_part(_none), do: []

  defp short(module), do: module |> String.split(".") |> List.last()
end
