defmodule Conformance.OSProcessTest do
  use ExUnit.Case, async: true

  alias Conformance.OSProcess

  # A pid can be reused once its process has gone, so a test that stops a program after the
  # fact must not kill whatever holds that pid by then.
  test "stops the process it started" do
    {port, os_pid} = sleeper()

    try do
      OSProcess.stop(port, os_pid)

      assert wait_until_gone(os_pid)
    after
      OSProcess.stop(port)
    end
  end

  test "leaves alone a process that is not the one it started" do
    {port, os_pid} = sleeper()

    try do
      OSProcess.stop(port, os_pid + 1)

      assert OSProcess.alive?(os_pid)
    after
      OSProcess.stop(port)
    end
  end

  defp sleeper do
    port =
      Port.open({:spawn_executable, System.find_executable("sleep")}, [:binary, args: ["60"]])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  # A stopped process may stay listed until its parent collects it.
  defp wait_until_gone(os_pid) do
    Enum.any?(1..100, fn _ ->
      not OSProcess.alive?(os_pid) or (Process.sleep(50) && false)
    end)
  end
end
