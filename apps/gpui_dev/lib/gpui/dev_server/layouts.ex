defmodule GPUI.DevServer.Layouts do
  @moduledoc false

  use Phoenix.Component

  @spec root(map()) :: Phoenix.LiveView.Rendered.t()
  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="h-full">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Phoenix.Controller.get_csrf_token()} />
        <title>GPUI Dev</title>
        <link rel="icon" href="data:," />
        <script src="https://cdn.tailwindcss.com">
        </script>
        <script src="/assets/phoenix/phoenix.min.js">
        </script>
        <script src="/assets/plv/phoenix_live_view.js">
        </script>
        <script>
          const Hooks = {};

          // Keeps a log panel pinned to the bottom unless the user scrolled up.
          Hooks.ScrollBottom = {
            mounted() { this.atBottom = true; this.scroll(); },
            beforeUpdate() {
              const el = this.el;
              this.atBottom = el.scrollTop + el.clientHeight >= el.scrollHeight - 20;
            },
            updated() { if (this.atBottom) this.scroll(); },
            scroll() { this.el.scrollTop = this.el.scrollHeight; }
          };

          let liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
            hooks: Hooks,
            params: { _csrf_token: document.querySelector("meta[name='csrf-token']").getAttribute("content") }
          });
          liveSocket.connect();
        </script>
        <style>
          .mono { font-family: ui-monospace, monospace; font-size: 0.75rem; }
        </style>
      </head>
      <body class="h-full bg-zinc-950 text-zinc-200">
        {@inner_content}
      </body>
    </html>
    """
  end
end
