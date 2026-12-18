defmodule GPUI.Native.SystemTextScaleE2ETest do
  use ExUnit.Case, async: true

  @moduletag :e2e
  @moduletag timeout: 60_000

  @tag :tmp_dir
  @tag skip: not match?({:unix, :linux}, :os.type()) && "reads GNOME's setting: Linux only"
  test "without a portal, GNOME's text-scaling-factor is read with gsettings inside the BEAM",
       %{tmp_dir: dir} do
    # A gsettings that answers as GNOME's does at 1.5, and a session bus with no portal.
    gsettings = Path.join(dir, "gsettings")

    File.write!(gsettings, """
    #!/bin/sh
    [ "$*" = "get org.gnome.desktop.interface text-scaling-factor" ] && echo 1.5
    """)

    File.chmod!(gsettings, 0o755)

    # A fresh VM, so the native library connects to the bus given here: the BEAM ignores
    # SIGCHLD, as in any application, so gsettings' exit status can't be collected.
    code_path = for path <- :code.get_path(), do: ["-pa", to_string(path)]

    {output, 0} =
      System.cmd(
        System.find_executable("elixir"),
        List.flatten(code_path) ++
          ["-e", ~s|IO.inspect(GPUI.Native.Backend.text_scale("read", 0.0))|],
        env: [
          {"PATH", dir <> ":" <> System.get_env("PATH")},
          {"DBUS_SESSION_BUS_ADDRESS", "unix:path=" <> Path.join(dir, "no-bus")},
          {"XDG_CURRENT_DESKTOP", "GNOME"}
        ],
        stderr_to_stdout: true
      )

    assert output =~ "{:ok, {1.5, false}}"
  end
end
