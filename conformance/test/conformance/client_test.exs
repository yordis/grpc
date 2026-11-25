defmodule Conformance.ClientTest do
  # The adapter comes from the OS environment, which is global to the VM.
  use ExUnit.Case, async: false

  @var "CONFORMANCE_CLIENT_ADAPTER"

  setup do
    previous = System.get_env(@var)

    on_exit(fn ->
      if previous, do: System.put_env(@var, previous), else: System.delete_env(@var)
    end)
  end

  test "the adapter is required, a client never falls back to one" do
    System.delete_env(@var)

    assert_raise System.EnvError, ~r/#{@var}/, fn -> Conformance.Client.adapter() end
  end

  test "each supported adapter name selects its adapter" do
    System.put_env(@var, "mint")
    assert Conformance.Client.adapter() == GRPC.Client.Adapters.Mint

    System.put_env(@var, "gun")
    assert Conformance.Client.adapter() == GRPC.Client.Adapters.Gun
  end

  test "an unknown adapter name is rejected" do
    System.put_env(@var, "hackney")

    assert_raise ArgumentError, ~r/hackney/, fn -> Conformance.Client.adapter() end
  end
end
