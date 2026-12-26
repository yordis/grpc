defmodule GRPC.Integration.MintAbandonedStreamTest do
  use GRPC.Integration.TestCase, async: false

  alias GRPC.Client.Adapters.{Gun, Mint}
  alias Routeguide.RouteGuide.Stub

  defmodule OpenServer do
    use GRPC.Server, service: Routeguide.RouteGuide.Service

    def list_features(_rectangle, stream) do
      send(:persistent_term.get({__MODULE__, :observer}), {:handler, self()})
      GRPC.Server.send_reply(stream, %Routeguide.Feature{name: "first"})

      receive do
        :release -> :ok
      end
    end
  end

  defmodule FiniteServer do
    use GRPC.Server, service: Routeguide.RouteGuide.Service

    def list_features(_rectangle, stream) do
      for name <- ["first", "second"] do
        GRPC.Server.send_reply(stream, %Routeguide.Feature{name: name})
      end
    end
  end

  setup do
    :persistent_term.put({OpenServer, :observer}, self())
    on_exit(fn -> :persistent_term.erase({OpenServer, :observer}) end)
  end

  @tag :mint_abandon
  test "Mint resets a server stream when its caller stops reading" do
    run_server(OpenServer, fn port ->
      assert_partial_read_releases(port, Mint)
    end)
  end

  test "Gun resets a server stream when its caller stops reading" do
    run_server(OpenServer, fn port ->
      assert_partial_read_releases(port, Gun)
    end)
  end

  test "Mint reads a complete server stream" do
    run_server(FiniteServer, fn port ->
      {:ok, channel} = GRPC.Stub.connect("localhost:#{port}", adapter: Mint)

      try do
        {:ok, replies} = Stub.list_features(channel, %Routeguide.Rectangle{})

        assert [
                 {:ok, %Routeguide.Feature{name: "first"}},
                 {:ok, %Routeguide.Feature{name: "second"}}
               ] = Enum.to_list(replies)
      after
        GRPC.Stub.disconnect(channel)
      end
    end)
  end

  defp assert_partial_read_releases(port, adapter) do
    {:ok, channel} = GRPC.Stub.connect("localhost:#{port}", adapter: adapter)

    try do
      {:ok, replies} = Stub.list_features(channel, %Routeguide.Rectangle{})

      assert_receive {:handler, handler}, 5_000
      monitor = Process.monitor(handler)
      assert Process.alive?(handler)

      assert [{:ok, %Routeguide.Feature{name: "first"}}] = Enum.take(replies, 1)
      assert_receive {:DOWN, ^monitor, :process, ^handler, _reason}, 5_000
    after
      GRPC.Stub.disconnect(channel)
    end
  end
end
