defmodule GRPC.Integration.ClientReplyDecodeTest do
  use ExUnit.Case, async: true

  alias GRPC.Client.Adapters.{Gun, Mint}

  defmodule ReplyServer do
    def init(req, {shape, kind} = state) do
      {:ok, _, req} = :cowboy_req.read_body(req)

      body =
        case {shape, kind} do
          {:unary, :valid} -> Protobuf.encode(%Helloworld.HelloReply{message: "ok"})
          {:server_stream, :valid} -> Protobuf.encode(%Routeguide.Feature{name: "ok"})
          {_, :invalid} -> ~s({"message":"ok"})
        end

      req = :cowboy_req.stream_reply(200, %{"content-type" => "application/grpc"}, req)
      :ok = :cowboy_req.stream_body(<<0, byte_size(body)::32, body::binary>>, :nofin, req)
      :ok = :cowboy_req.stream_trailers(%{"grpc-status" => "0"}, req)
      {:ok, req, state}
    end
  end

  defp connect(shape, kind, adapter) do
    ref = make_ref()
    dispatch = :cowboy_router.compile([{:_, [{:_, ReplyServer, {shape, kind}}]}])
    {:ok, _} = :cowboy.start_clear(ref, [port: 0], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)

    {:ok, channel} = GRPC.Stub.connect("localhost:#{:ranch.get_port(ref)}", adapter: adapter)
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    channel
  end

  for adapter <- [Gun, Mint] do
    describe "#{inspect(adapter)}" do
      @describetag adapter: adapter

      test "invalid unary protobuf returns an RPC error", %{adapter: adapter} do
        channel = connect(:unary, :invalid, adapter)

        assert {:error, %GRPC.RPCError{status: 13}} =
                 Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{})
      end

      test "invalid streamed protobuf returns an RPC error item", %{adapter: adapter} do
        channel = connect(:server_stream, :invalid, adapter)

        assert {:ok, replies} =
                 Routeguide.RouteGuide.Stub.list_features(channel, %Routeguide.Rectangle{})

        assert [{:error, %GRPC.RPCError{status: 13}}] = Enum.to_list(replies)
      end

      test "valid unary protobuf succeeds", %{adapter: adapter} do
        channel = connect(:unary, :valid, adapter)

        assert {:ok, %Helloworld.HelloReply{message: "ok"}} =
                 Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{})
      end

      test "valid streamed protobuf succeeds", %{adapter: adapter} do
        channel = connect(:server_stream, :valid, adapter)

        assert {:ok, replies} =
                 Routeguide.RouteGuide.Stub.list_features(channel, %Routeguide.Rectangle{})

        assert [{:ok, %Routeguide.Feature{name: "ok"}}] = Enum.to_list(replies)
      end
    end
  end
end
