defmodule GPUI.Inspector.Trace.Viewer do
  @moduledoc false
  # The `index.html` of a trace directory: one page, its style inline, no script and
  # nothing loaded from elsewhere; screenshots are the PNGs next to it. Each step is a
  # <details> block, failed ones open.

  @doc "The page for a trace read with `GPUI.Inspector.Trace.read/1`."
  @spec render(map()) :: iodata()
  def render(%{trace: header, steps: steps, ended: ended}) do
    failed = Enum.count(steps, &(&1["ok"] != true))
    title = escape(header["name"] || header["app"] || "GPUI trace")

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
      <p class="meta"><a href="flow.json">flow.json</a> · <a href="trace.jsonl">trace.jsonl</a></p>
      </header>
      <main>
      """,
      if(steps == [],
        do: ~s(<p class="meta">No steps were recorded.</p>),
        else: Enum.map(steps, &step/1)
      ),
      """
      </main>
      </body>
      </html>
      """
    ]
  end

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
  defp step(step) do
    ok? = step["ok"] == true
    index = escape(step["index"])

    [
      ~s(<details id="step-#{index}" class="step #{if ok?, do: "ok", else: "failed"}"#{if ok?, do: "", else: " open"}>),
      "<summary>",
      ~s(<span class="index">#{index}</span>),
      ~s(<span class="cmd">#{escape(step["cmd"])}</span>),
      ~s(<span class="args">#{escape(summary_args(step["args"]))}</span>),
      ~s(<span class="verdict">#{escape(status(step))}</span>),
      ~s(<span class="ms">#{escape(step["duration_ms"])} ms</span>),
      "</summary>",
      ~s(<div class="body">),
      shots(step["screenshots"]),
      section("Arguments", json(step["args"])),
      if(ok?,
        do: section("Result", json(step["result"])),
        else: ~s(<h3>Error</h3><pre class="error">#{escape(step["error"])}</pre>)
      ),
      logs(step["logs"]),
      if(step["aria_snapshot"],
        do: section("Accessibility outline after", escape(step["aria_snapshot"])),
        else: []
      ),
      ~s(<p class="meta">#{escape(step["time"])}#{if step["window"], do: " · window #{escape(step["window"])}", else: ""}</p>),
      "</div></details>\n"
    ]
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
    """
  end
end
