defmodule Conformance.OSProcess do
  @moduledoc false

  def stop(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> stop(port, os_pid)
      nil -> :ok
    end
  end

  def stop(port, os_pid) do
    if Port.info(port, :os_pid) == {:os_pid, os_pid} do
      System.cmd("kill", [Integer.to_string(os_pid)], stderr_to_stdout: true)
    end

    :ok
  end

  def alive?(os_pid) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true))
  end
end
