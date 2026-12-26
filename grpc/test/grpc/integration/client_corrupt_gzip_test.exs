defmodule GRPC.Integration.ClientCorruptGzipTest do
  use ExUnit.Case, async: true

  alias GRPC.Client.Adapters.{Gun, Mint}

  @internal GRPC.Status.internal()

  defmodule ReplyHandler do
    def init(req, state) do
      {:ok, _, req} = :cowboy_req.read_body(req)
      garbage = "this is not gzip data"

      req =
        :cowboy_req.stream_reply(
          200,
          %{"content-type" => "application/grpc", "grpc-encoding" => "gzip"},
          req
        )

      :ok = :cowboy_req.stream_body(<<1, byte_size(garbage)::32, garbage::binary>>, :nofin, req)
      :ok = :cowboy_req.stream_trailers(%{"grpc-status" => "0"}, req)
      {:ok, req, state}
    end
  end

  for adapter <- [Gun, Mint] do
    test "#{inspect(adapter)} returns INTERNAL for a corrupt gzip reply and keeps the caller alive" do
      ref = {__MODULE__, make_ref()}
      dispatch = :cowboy_router.compile([{:_, [{:_, ReplyHandler, nil}]}])
      {:ok, _} = :cowboy.start_clear(ref, [port: 0], %{env: %{dispatch: dispatch}})
      on_exit(fn -> :cowboy.stop_listener(ref) end)

      {:ok, channel} =
        GRPC.Stub.connect("localhost:#{:ranch.get_port(ref)}",
          adapter: unquote(adapter),
          accepted_compressors: [GRPC.Compressor.Gzip]
        )

      on_exit(fn -> GRPC.Stub.disconnect(channel) end)
      caller = self()

      assert {:error,
              %GRPC.RPCError{status: @internal, message: "Message could not be decompressed."}} =
               Helloworld.Greeter.Stub.say_hello(
                 channel,
                 %Helloworld.HelloRequest{name: "caller"},
                 timeout: 1_000
               )

      assert Process.alive?(caller)
    end
  end
end
