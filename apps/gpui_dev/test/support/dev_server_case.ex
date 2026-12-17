defmodule GPUI.TestSupport.DevServer.Case do
  @moduledoc false
  # Starts the dev server's PubSub and launcher (no HTTP listener) for a test.

  use ExUnit.CaseTemplate

  using do
    quote do
      import GPUI.TestSupport.DevServer.Case
    end
  end

  setup do
    start_supervised!({Phoenix.PubSub, name: GPUI.DevServer.PubSub})
    start_supervised!(GPUI.DevServer.Launcher)
    :ok
  end
end
