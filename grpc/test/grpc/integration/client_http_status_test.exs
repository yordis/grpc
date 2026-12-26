defmodule GRPC.Integration.ClientHttpStatusTest do
  use ExUnit.Case, async: true

  alias GRPC.Client.Adapters.{Gun, Mint}
  alias GRPC.Integration.ScriptedH2Server

  defmodule Proxy do
    def init(req, {status, headers, body} = response) do
      {:ok, _, req} = :cowboy_req.read_body(req)
      {:ok, :cowboy_req.reply(status, headers, body, req), response}
    end
  end

  # https://github.com/grpc/grpc/blob/master/doc/http-grpc-status-mapping.md
  @mapping [
    {400, GRPC.Status.internal()},
    {401, GRPC.Status.unauthenticated()},
    {403, GRPC.Status.permission_denied()},
    {404, GRPC.Status.unimplemented()},
    {429, GRPC.Status.unavailable()},
    {502, GRPC.Status.unavailable()},
    {503, GRPC.Status.unavailable()},
    {504, GRPC.Status.unavailable()},
    {418, GRPC.Status.unknown()},
    {505, GRPC.Status.unknown()}
  ]

  defp connect(port, adapter) do
    channel = ScriptedH2Server.connect(port, adapter)
    channel
  end

  for adapter <- [Gun, Mint], {http_status, grpc_status} <- @mapping do
    describe "with the #{inspect(adapter)} adapter and HTTP #{http_status}" do
      @describetag adapter: adapter, http_status: http_status, grpc_status: grpc_status

      test "a unary call without grpc-status fails with the mapped status", ctx do
        port =
          ScriptedH2Server.start([
            {:headers, [{":status", "#{ctx.http_status}"}, {"content-type", "text/plain"}], :fin}
          ])

        channel = connect(port, ctx.adapter)

        assert {:error, %GRPC.RPCError{status: status}} =
                 Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{name: "x"})

        assert status == ctx.grpc_status
      end

      test "a server stream without grpc-status fails with the mapped status", ctx do
        port =
          ScriptedH2Server.start([
            {:headers, [{":status", "#{ctx.http_status}"}, {"content-type", "text/plain"}]},
            {:data, "nope", :fin}
          ])

        channel = connect(port, ctx.adapter)

        result = Routeguide.RouteGuide.Stub.list_features(channel, %Routeguide.Rectangle{})

        error =
          case result do
            {:error, error} ->
              error

            {:ok, replies} ->
              Enum.find_value(replies, fn
                {:error, e} -> e
                _ -> nil
              end)
          end

        assert %GRPC.RPCError{status: status} = error
        assert status == ctx.grpc_status
      end
    end
  end

  for adapter <- [Gun, Mint] do
    describe "proxy responses with the #{inspect(adapter)} adapter" do
      @describetag adapter: adapter

      test "a proxy error body is not a streamed gRPC message", %{adapter: adapter} do
        channel = connect_proxy(adapter, 503, %{"content-type" => "text/plain"}, "unavailable")

        assert {:error, %GRPC.RPCError{status: 14}} =
                 Routeguide.RouteGuide.Stub.list_features(channel, %Routeguide.Rectangle{})
      end

      test "an explicit gRPC error takes precedence over the HTTP status", %{adapter: adapter} do
        headers = %{
          "content-type" => "application/grpc",
          "grpc-status" => "7",
          "grpc-message" => "access%20denied"
        }

        channel = connect_proxy(adapter, 401, headers, "")

        assert {:error, %GRPC.RPCError{status: 7, message: "access denied"}} =
                 Helloworld.Greeter.Stub.say_hello(channel, %Helloworld.HelloRequest{})
      end
    end
  end

  defp connect_proxy(adapter, status, headers, body) do
    ref = make_ref()
    dispatch = :cowboy_router.compile([{:_, [{:_, Proxy, {status, headers, body}}]}])
    {:ok, _} = :cowboy.start_clear(ref, [port: 0], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)

    {:ok, channel} = GRPC.Stub.connect("localhost:#{:ranch.get_port(ref)}", adapter: adapter)
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    channel
  end
end
