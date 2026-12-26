defmodule GRPC.Integration.ClientContentTypeTest do
  use ExUnit.Case, async: true

  alias GRPC.Client.Adapters.{Gun, Mint}

  @unknown GRPC.Status.unknown()

  defmodule ReplyHandler do
    def init(req, content_type) do
      {:ok, _, req} = :cowboy_req.read_body(req)
      req = :cowboy_req.stream_reply(200, %{"content-type" => content_type}, req)
      reply = Protobuf.encode(%Helloworld.HelloReply{message: "reply"})
      :ok = :cowboy_req.stream_body(<<0, byte_size(reply)::32, reply::binary>>, :nofin, req)
      :ok = :cowboy_req.stream_trailers(%{"grpc-status" => "0"}, req)
      {:ok, req, nil}
    end
  end

  for adapter <- [Gun, Mint] do
    test "#{inspect(adapter)} rejects a non-gRPC Content-Type despite valid gRPC frames" do
      channel = connect(unquote(adapter), "image/jpeg")

      assert {:error, %GRPC.RPCError{status: @unknown}} =
               Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{},
                 timeout: 1_000
               )
    end

    test "#{inspect(adapter)} accepts the same reply with a gRPC Content-Type" do
      channel = connect(unquote(adapter), "application/grpc")

      assert {:ok, %Helloworld.HelloReply{message: "reply"}} =
               Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{},
                 timeout: 1_000
               )
    end
  end

  defp connect(adapter, content_type) do
    ref = {__MODULE__, make_ref()}
    dispatch = :cowboy_router.compile([{:_, [{:_, ReplyHandler, content_type}]}])
    {:ok, _} = :cowboy.start_clear(ref, [port: 0], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)

    {:ok, channel} = GRPC.Stub.connect("localhost:#{:ranch.get_port(ref)}", adapter: adapter)
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    channel
  end
end
