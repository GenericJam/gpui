defmodule GPUI.Inspector.DiagnosticsTest do
  # The native backend is configured for the whole VM.
  use GPUI.Test, async: false

  alias GPUI.Inspector.Diagnostics

  @release %{
    version: "0.2.0-carascan.1",
    target: "x86_64-pc-windows-msvc",
    variant: "vanilla-inspect",
    artifact:
      "gpui_nif-v0.2.0-carascan.1-nif-2.15-x86_64-pc-windows-msvc--vanilla-inspect.dll.tar.gz",
    checksum: "sha256:0123"
  }

  # A native backend as GPUI.Native.NIF answers when it loaded a precompiled release
  # artifact (the workflow passed the variant and commit to the build) or a source build.
  defmodule Backend do
    def compiled?, do: true

    def native_build do
      {:ok,
       %{
         variant: "vanilla-inspect",
         features: ["vanilla-host", "inspect"],
         profile: "release",
         source: "D:/a/gpui/gpui/apps/gpui_native/native",
         commit: "4f1c0de",
         path: "c:/app/_build/dev/lib/gpui_native/priv/native/gpui_nif.dll",
         modified: 1_766_000_000
       }}
    end

    def precompiled, do: :persistent_term.get({__MODULE__, :precompiled})
  end

  defmodule App do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, []}
  end

  setup do
    previous = Application.get_env(:gpui, :native_backend)
    Application.put_env(:gpui, :native_backend, Backend)

    on_exit(fn ->
      :persistent_term.erase({Backend, :precompiled})

      if previous,
        do: Application.put_env(:gpui, :native_backend, previous),
        else: Application.delete_env(:gpui, :native_backend)
    end)

    %{runtime: start_runtime!(App)}
  end

  test "health names the precompiled release the native library came from",
       %{runtime: runtime} do
    :persistent_term.put({Backend, :precompiled}, @release)

    assert %{
             variant: "vanilla-inspect",
             commit: "4f1c0de",
             built_at: "2025-12-17T19:33:20Z",
             precompiled: @release
           } = Diagnostics.health(runtime).native

    :persistent_term.put({Backend, :precompiled}, nil)
    assert %{variant: "vanilla-inspect", precompiled: nil} = Diagnostics.health(runtime).native
  end
end
