# The headless app GPUI.Native.WindowStatesE2ETest drives (`HeadlessProcess.start!/3` with
# `app:`): `window_states_view.exs`'s, titled GPUI_HEADLESS_E2E_TITLE.

Code.require_file("window_states_view.exs", __DIR__)

# The supervisor is linked to the process running this script, which must stay alive.
{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {GPUI.TestSupport.WindowStatesApp,
       args: %{title: System.fetch_env!("GPUI_HEADLESS_E2E_TITLE")},
       name: GPUI.TestSupport.WindowStatesApp.Runtime}
    ],
    strategy: :one_for_one
  )

Process.sleep(:infinity)
