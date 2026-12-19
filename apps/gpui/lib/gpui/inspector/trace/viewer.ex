defmodule GPUI.Inspector.Trace.Viewer do
  @moduledoc false
  # The `index.html` of a trace directory: one page, its style inline, no script and
  # nothing loaded from elsewhere; screenshots are the PNGs next to it. Each step is a
  # <details> block, failed ones open. A trace's video (an animated PNG) plays beside
  # the steps, each step marked with when it started in it. The trace's coverage, when it
  # has a `coverage.json`, comes before the steps.

  @doc "The page for a trace read with `GPUI.Inspector.Trace.read/1`."
  @spec render(map()) :: iodata()
  def render(%{trace: header, steps: steps, ended: ended} = trace) do
    failed = Enum.count(steps, &(&1["ok"] != true))
    title = escape(header["name"] || header["app"] || "GPUI trace")
    video = ended && ended["video"]
    started = if video_file?(video), do: parse_time(header["started_at"])

    [
      """
      <!DOCTYPE html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>#{title} — trace</title>
      <style>#{style()}</style>
      </head>
      <body>
      <header>
      <h1>#{title}</h1>
      <p class="meta">
      """,
      meta_line(header, steps, failed, ended),
      """
      </p>
      <p class="meta"><a href="flow.json">flow.json</a> · <a href="trace.jsonl">trace.jsonl</a>#{if trace[:coverage], do: ~s( · <a href="coverage.json">coverage.json</a>)}</p>
      </header>
      """,
      ~s(<div class="#{if video, do: "layout with-video", else: "layout"}"><main>),
      coverage(trace[:coverage]),
      if(steps == [],
        do: ~s(<p class="meta">No steps were recorded.</p>),
        else: Enum.map(steps, &step(&1, started))
      ),
      "</main>",
      video_aside(video),
      """
      </div>
      </body>
      </html>
      """
    ]
  end

  # Only the trace's own `video.png`, never another URL.
  defp video_file?(%{"file" => "video.png"}), do: true
  defp video_file?(_video), do: false

  defp video_aside(nil), do: []

  defp video_aside(%{"file" => "video.png"} = video) do
    facts =
      [
        video["frames"] && "#{escape(video["frames"])} frames",
        video["duration_ms"] && "#{seconds(video["duration_ms"])} s",
        video["width"] && "#{escape(video["width"])}×#{escape(video["height"])} px",
        video["stopped"] && "recording #{escape(video["stopped"])}"
      ]
      |> Enum.reject(&(&1 in [nil, false]))
      |> Enum.intersperse(" · ")

    [
      ~s(<aside><h3>Video</h3><a href="video.png"><img class="video" src="video.png" alt="the window during the trace"></a>),
      ~s(<p class="meta">),
      facts,
      ~s(</p><p class="meta">Each step shows when it started in the video.</p></aside>)
    ]
  end

  defp video_aside(%{"error" => error}),
    do: ~s(<aside><h3>Video</h3><p class="meta">No video: #{escape(error)}</p></aside>)

  defp video_aside(_other), do: []

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, time, _offset} -> time
      _invalid -> nil
    end
  end

  defp parse_time(_none), do: nil

  # When the step began in the video, as m:ss.s.
  defp at_in_video(nil, _step), do: []

  defp at_in_video(started, step) do
    case parse_time(step["time"]) do
      nil ->
        []

      time ->
        ms = max(DateTime.diff(time, started, :millisecond), 0)
        tenths = div(rem(ms, 60_000), 100)

        at =
          "#{div(ms, 60_000)}:#{String.pad_leading("#{div(tenths, 10)}", 2, "0")}.#{rem(tenths, 10)}"

        ~s(<span class="at" title="when it started in the video">#{at}</span>)
    end
  end

  defp seconds(ms) when is_number(ms), do: :erlang.float_to_binary(ms / 1000, decimals: 1)
  defp seconds(_other), do: "?"

  defp meta_line(header, steps, failed, ended) do
    parts =
      [
        header["app"] && "app " <> escape(header["app"]),
        header["started_at"] && "started " <> escape(header["started_at"]),
        header["os"] && escape(header["os"]),
        "#{length(steps)} steps",
        failed > 0 && ~s(<span class="bad">#{failed} failed</span>),
        ended && "stopped: " <> escape(ended["reason"]),
        is_nil(ended) && "still recording, or cut short",
        header["screenshots"] == false && "screenshots off"
      ]
      |> Enum.reject(&(&1 in [nil, false]))

    Enum.intersperse(parts, " · ")
  end

  # Everything a step line holds is data (a crafted or corrupt trace.jsonl included): each
  # value is escaped where it lands, and only screenshot files of this trace are linked.
  defp step(step, video_started) do
    ok? = step["ok"] == true
    index = escape(step["index"])

    [
      ~s(<details id="step-#{index}" class="step #{if ok?, do: "ok", else: "failed"}"#{if ok?, do: "", else: " open"}>),
      "<summary>",
      ~s(<span class="index">#{index}</span>),
      ~s(<span class="cmd">#{escape(step["cmd"])}</span>),
      ~s(<span class="args">#{escape(summary_args(step["args"]))}</span>),
      ~s(<span class="verdict">#{escape(status(step))}</span>),
      perf_summary(step["perf"]),
      ~s(<span class="ms">#{escape(step["duration_ms"])} ms</span>),
      at_in_video(video_started, step),
      "</summary>",
      ~s(<div class="body">),
      shots(step["screenshots"]),
      section("Arguments", json(step["args"])),
      if(ok?,
        do: section("Result", json(step["result"])),
        else: ~s(<h3>Error</h3><pre class="error">#{escape(step["error"])}</pre>)
      ),
      logs(step["logs"]),
      perf(step["perf"]),
      if(step["aria_snapshot"],
        do: section("Accessibility outline after", escape(step["aria_snapshot"])),
        else: []
      ),
      ~s(<p class="meta">#{escape(step["time"])}#{if step["window"], do: " · window #{escape(step["window"])}", else: ""}</p>),
      "</div></details>\n"
    ]
  end

  # A `coverage.json` (`GPUI.Inspector.Coverage`), read like trace.jsonl: every value is
  # escaped where it lands.
  defp coverage(%{"views" => views} = report) when is_list(views) do
    [
      ~s(<details class="coverage" open><summary><span class="cmd">Coverage</span><span class="args">),
      coverage_counts(report["summary"]),
      ~s(</span></summary><div class="body">),
      ~s(<p class="meta">),
      escape(report["summary_line"]),
      ~s( · <a href="coverage.json">coverage.json</a></p>),
      for(%{} = view <- views, do: coverage_view(view)),
      case List.wrap(report["never_rendered"]) do
        [] ->
          []

        modules ->
          ["<h3>Never rendered</h3><p>", escape(Enum.map_join(modules, ", ", &plain/1)), "</p>"]
      end,
      "</div></details>\n"
    ]
  end

  defp coverage(_none), do: []

  defp coverage_counts(%{
         "views" => %{} = views,
         "events" => %{} = events,
         "elements" => %{} = elements
       }) do
    escape(
      "#{plain(views["rendered"])}/#{plain(views["known"])} views rendered · " <>
        "#{plain(events["handled"])}/#{plain(events["bound"])} bound events handled · " <>
        "#{plain(elements["acted"])}/#{plain(elements["with_handlers"])} elements acted on"
    )
  end

  defp coverage_counts(_none), do: []

  defp coverage_view(view) do
    bound =
      for %{"bindings" => [_ | _]} = event <- List.wrap(view["events"]),
          event["observer"] != true,
          do: event

    elements = for %{} = element <- List.wrap(view["elements"]), do: element

    events =
      for %{"event" => name} = event <- List.wrap(view["events"]), into: %{}, do: {name, event}

    never_handled =
      for entry <- List.wrap(view["never_handled"]),
          event = never_handled_entry(entry, events),
          event != nil,
          do: event

    never_acted = for %{} = element <- List.wrap(view["never_acted"]), do: element

    windows =
      for %{"title" => title} <- List.wrap(view["windows"]), title != nil, do: plain(title)

    [
      "<h3>",
      escape(view["module"]),
      if(windows == [], do: [], else: [" (", escape(Enum.join(windows, ", ")), ")"]),
      "</h3>",
      ~s(<p class="meta">),
      escape(
        "#{Enum.count(bound, &(&1["handled"] != 0))} of #{length(bound)} bound events handled · " <>
          "#{Enum.count(elements, &(&1["acted"] == true))} of #{length(elements)} elements acted on"
      ),
      "</p>",
      if(never_handled == [],
        do: [],
        else: [
          "<table><tr><th>never handled</th><th>bound by</th><th>where</th></tr>",
          Enum.map(never_handled, &never_handled_row/1),
          "</table>"
        ]
      ),
      if(never_acted == [],
        do: [],
        else: [
          ~s(<p class="meta">Never acted on:</p><ul>),
          for(element <- never_acted, do: ["<li>", escape(describe(element)), "</li>"]),
          "</ul>"
        ]
      ),
      case List.wrap(view["handled_unbound"]) do
        [] ->
          []

        names ->
          [
            ~s(<p class="meta">Handled, bound by no template: ),
            escape(Enum.map_join(names, ", ", &plain/1)),
            "</p>"
          ]
      end
    ]
  end

  # A report from before binding locations (#86) lists never-handled events by name: its
  # entry in `events` stands for it, which has no `locations` either.
  defp never_handled_entry(%{} = entry, _events), do: entry

  defp never_handled_entry(name, events) when is_binary(name),
    do: Map.get(events, name, %{"event" => name})

  defp never_handled_entry(_other, _events), do: nil

  defp never_handled_row(event) do
    where =
      case event["locations"] do
        nil ->
          "not recorded (a report from before locations)"

        locations ->
          case for(
                 %{"file" => file, "line" => line} <- List.wrap(locations),
                 do: "#{plain(file)}:#{plain(line)}"
               ) do
            [] -> "its name is built at runtime"
            places -> Enum.join(places, ", ")
          end
      end

    where = if event["rendered"] == false, do: where <> " (never rendered)", else: where

    [
      ~s(<tr class="bad"><td>),
      escape(event["event"]),
      "</td><td>",
      escape(Enum.map_join(List.wrap(event["bindings"]), ", ", &plain/1)),
      "</td><td>",
      escape(where),
      "</td></tr>"
    ]
  end

  # `button #delete "Delete" (click: delete)`.
  defp describe(element) do
    events =
      case element["events"] do
        %{} = events ->
          Enum.map_join(events, ", ", fn {attr, event} -> "#{attr}: #{plain(event)}" end)

        _none ->
          ""
      end

    [
      plain(element["tag"] || "element"),
      element["id"] && "#" <> plain(element["id"]),
      (element["label"] || element["text"]) && inspect(plain(element["label"] || element["text"])),
      events != "" && "(#{events})"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp status(%{"ok" => true, "verdict" => verdict}) when is_binary(verdict), do: "✓ " <> verdict
  defp status(%{"ok" => true}), do: "✓"
  defp status(%{"error" => error}), do: "✗ " <> first_line(error)
  defp status(_step), do: "✗"

  defp first_line(text),
    do: text |> plain() |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 160)

  defp summary_args(args) when is_map(args) and map_size(args) == 0, do: ""
  defp summary_args(args), do: args |> JSON.encode!() |> String.slice(0, 160)

  defp shots(%{} = files) when map_size(files) > 0 do
    [
      ~s(<div class="shots">),
      for moment <- ~w(before after expected actual diff),
          file = files[moment],
          shot_file?(file) do
        ~s(<figure><figcaption>#{moment}</figcaption><a href="#{file}"><img src="#{file}" alt="#{moment}"></a></figure>)
      end,
      "</div>"
    ]
  end

  defp shots(reason) when is_binary(reason),
    do: ~s(<p class="meta">Screenshots #{escape(reason)}</p>)

  defp shots(_none), do: []

  # Only the trace's own screenshots: `shots/0003-after.png` or a comparison's
  # `shots/0003/login-form-diff.png`, never another URL.
  defp shot_file?(file),
    do:
      is_binary(file) and
        file =~ ~r{\Ashots/[0-9]+(-[a-z]+|/[A-Za-z0-9_][A-Za-z0-9_.-]*-[a-z]+)\.png\z}

  defp logs([_ | _] = entries) do
    lines =
      for %{} = entry <- entries do
        ~s(<div class="log #{escape(entry["level"])}">#{escape(entry["level"])} #{escape(entry["message"])}</div>)
      end

    ["<h3>Logged</h3>", lines]
  end

  defp logs(_none), do: []

  # The frames drawn during the step (all windows) and their slowest, in the summary line.
  defp perf_summary(%{"windows" => [_ | _] = windows}) do
    frames = Enum.sum_by(windows, &(&1["frames"] || 0))

    slowest =
      windows |> Enum.map(& &1["max_ms"]) |> Enum.filter(&is_number/1) |> Enum.max(fn -> nil end)

    slow? = Enum.any?(windows, &((&1["slow"] || 0) > 0))

    ~s(<span class="perf#{if slow?, do: " slow", else: ""}" title="frames drawn during the step, slowest build and paint">#{escape(frames)} frames#{if slowest, do: " · max #{escape(slowest)} ms", else: ""}</span>)
  end

  defp perf_summary(_none), do: []

  defp perf(%{} = perf) do
    windows =
      for %{} = window <- List.wrap(perf["windows"]) do
        "window #{escape(window["window"])}: #{escape(window["frames"])} frames, avg " <>
          "#{escape(window["avg_ms"])} ms, p95 #{escape(window["p95_ms"])} ms, max " <>
          "#{escape(window["max_ms"])} ms, #{escape(window["slow"])} slow\n"
      end

    memory =
      case perf["memory"] do
        %{} = memory ->
          "memory: BEAM #{escape(memory["beam_mb"])} MB (#{signed(memory["beam_growth_mb"])})" <>
            if(memory["rss_mb"],
              do:
                ", resident #{escape(memory["rss_mb"])} MB (#{signed(memory["rss_growth_mb"])})",
              else: ""
            )

        _none ->
          ""
      end

    section("Performance", [if(windows == [], do: "no frames drawn\n", else: windows), memory])
  end

  defp perf(_none), do: []

  defp signed(mb) when is_number(mb) and mb >= 0, do: "+#{mb} MB"
  defp signed(mb) when is_number(mb), do: "#{mb} MB"
  defp signed(_unknown), do: "?"

  defp section(title, body), do: ["<h3>", title, "</h3><pre>", body, "</pre>"]

  defp json(nil), do: "null"

  defp json(value) do
    encoded = JSON.encode!(value)

    pretty =
      if function_exported?(:json, :format, 1),
        do: encoded |> :json.decode() |> :json.format() |> IO.iodata_to_binary(),
        else: encoded

    escape(pretty)
  end

  defp escape(nil), do: ""

  defp escape(value) do
    value
    |> plain()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  # Any JSON value as text: strings as they are, others as JSON.
  defp plain(text) when is_binary(text), do: text
  defp plain(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp plain(value), do: JSON.encode!(value)

  defp style do
    """
    body{font:14px/1.4 system-ui,sans-serif;margin:0;background:#111418;color:#e4e6ea}
    header{padding:12px 20px;border-bottom:1px solid #2a2f36}
    h1{font-size:18px;margin:0 0 4px}
    h3{font-size:12px;text-transform:uppercase;color:#8a93a0;margin:12px 0 4px}
    main{padding:12px 20px}
    a{color:#7cb7ff}
    .meta{color:#8a93a0;margin:2px 0;font-size:12px}
    .bad{color:#ff7b72;font-weight:600}
    .step{border:1px solid #2a2f36;border-radius:6px;margin:6px 0;background:#171b20}
    .step.failed{border-color:#a33}
    summary{cursor:pointer;padding:6px 10px;display:flex;gap:10px;align-items:baseline}
    summary .index{color:#8a93a0;min-width:2.5em;text-align:right}
    summary .cmd{font-weight:600;min-width:7em}
    summary .args{font-family:ui-monospace,monospace;font-size:12px;color:#b8c0cc;flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
    summary .verdict{color:#7ee787}
    .failed summary .verdict{color:#ff7b72}
    summary .ms{color:#8a93a0;font-size:12px}
    summary .perf{color:#8a93a0;font-size:12px;white-space:nowrap}
    summary .perf.slow{color:#e3b341}
    summary .at{color:#7cb7ff;font-size:12px;font-family:ui-monospace,monospace}
    .layout.with-video{display:grid;grid-template-columns:minmax(0,1fr) minmax(280px,40%);align-items:start}
    aside{position:sticky;top:0;padding:12px 20px 12px 0;max-height:100vh;overflow:auto}
    aside img.video{max-width:100%}
    .body{padding:0 12px 12px}
    pre{background:#0c0f12;border:1px solid #2a2f36;border-radius:4px;padding:8px;overflow:auto;max-height:24em;font-size:12px;white-space:pre-wrap}
    pre.error{color:#ff7b72}
    .shots{display:flex;gap:12px;flex-wrap:wrap}
    figure{margin:0}
    figcaption{font-size:12px;color:#8a93a0}
    img{max-width:480px;border:1px solid #2a2f36}
    .log{font-family:ui-monospace,monospace;font-size:12px}
    .log.error,.log.critical,.log.alert,.log.emergency{color:#ff7b72}
    .log.warning{color:#e3b341}
    .coverage{border:1px solid #2a2f36;border-radius:6px;margin:6px 0 12px;background:#171b20}
    .coverage ul{margin:2px 0;padding-left:20px;font-size:12px}
    table{border-collapse:collapse;font-size:12px;margin:4px 0}
    th,td{text-align:left;padding:2px 12px 2px 0;vertical-align:top}
    th{color:#8a93a0;font-weight:500}
    tr.bad td:first-child{color:#ff7b72}
    """
  end
end
