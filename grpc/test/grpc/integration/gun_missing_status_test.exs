defmodule GRPC.Integration.GunMissingStatusTest do
  use ExUnit.Case, async: true

  @unknown GRPC.Status.unknown()
  @permission_denied GRPC.Status.permission_denied()

  defmodule ReplyHandler do
    def init(req, trailers) do
      {:ok, _, req} = :cowboy_req.read_body(req)
      reply = Protobuf.encode(%Helloworld.HelloReply{message: "hello"})
      req = :cowboy_req.stream_reply(200, %{"content-type" => "application/grpc+proto"}, req)
      :ok = :cowboy_req.stream_body(<<0, byte_size(reply)::32, reply::binary>>, :nofin, req)
      :ok = :cowboy_req.stream_trailers(trailers, req)
      {:ok, req, trailers}
    end
  end

  test "a framed reply followed by trailers without grpc-status returns UNKNOWN" do
    assert {:error, %GRPC.RPCError{status: @unknown}} =
             call(%{"x-request-id" => "request-1"})
  end

  test "a framed reply followed by grpc-status 0 succeeds" do
    assert {:ok, %Helloworld.HelloReply{message: "hello"}} =
             call(%{"grpc-status" => "0", "x-request-id" => "request-1"})
  end

  test "a framed reply followed by an explicit error status preserves that status" do
    assert {:error, %GRPC.RPCError{status: @permission_denied, message: "denied"}} =
             call(%{"grpc-status" => "7", "grpc-message" => "denied"})
  end

  defp call(trailers) do
    ref = {__MODULE__, make_ref()}
    dispatch = :cowboy_router.compile([{:_, [{:_, ReplyHandler, trailers}]}])
    {:ok, _} = :cowboy.start_clear(ref, [port: 0], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)

    {:ok, channel} =
      GRPC.Stub.connect("localhost:#{:ranch.get_port(ref)}", adapter: GRPC.Client.Adapters.Gun)

    on_exit(fn -> GRPC.Stub.disconnect(channel) end)

    Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{name: "caller"})
  end
end
