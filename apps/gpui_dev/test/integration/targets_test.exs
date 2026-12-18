defmodule GPUI.DevServer.TargetsTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Targets

  @moduletag :tmp_dir
  @fake_app Path.expand("../support/fake_app.exs", __DIR__)

  # Windows leaves the command as it is (Ctrl-C reaches the whole console there).
  if match?({:win32, _}, :os.type()), do: @moduletag(skip: "no sh on Windows")

  test "an app started tied to this VM stops when the VM's end of it goes away", %{
    tmp_dir: tmp
  } do
    file = Path.join(tmp, "endpoint.json")
    ["sh" | args] = Targets.tied_to_this_vm(["elixir", @fake_app])

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        args: args,
        env: [{~c"GPUI_INSPECT_FILE", String.to_charlist(file)}]
      ])

    # The fake app announces itself once it serves; then this VM "dies": the port closes
    # as it would when the VM is killed at Ctrl-C's break prompt.
    os_pid = await_os_pid(file, 300)
    assert alive?(os_pid)
    Port.close(port)

    assert gone_within?(os_pid, 200), "the app #{os_pid} outlived the VM that started it"
  end

  # Bounded OS discovery: the endpoint file appears once the app booted.
  defp await_os_pid(file, tries) do
    case File.read(file) do
      {:ok, body} when body != "" ->
        JSON.decode!(body)["os_pid"]

      _not_yet when tries > 0 ->
        Process.sleep(50)
        await_os_pid(file, tries - 1)

      _never ->
        flunk("the fake app never started")
    end
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))

  defp gone_within?(os_pid, tries) do
    cond do
      not alive?(os_pid) -> true
      tries == 0 -> false
      true -> then(Process.sleep(50), fn :ok -> gone_within?(os_pid, tries - 1) end)
    end
  end
end
