defmodule GRPC.Server.Adapters.Cowboy.ErrorResponseHeadersTest do
  use GRPC.Integration.TestCase, async: false

  defmodule Server do
    use GRPC.Server, service: Helloworld.Greeter.Service

    def say_hello(%{name: "error"}, stream) do
      GRPC.Server.set_headers(stream, %{"x-request-id" => "from-header"})
      GRPC.Server.set_trailers(stream, %{"x-request-id" => "from-trailer"})
      raise GRPC.RPCError, status: :invalid_argument, message: "bad"
    end

    def say_hello(%{name: "success"}, stream) do
      GRPC.Server.set_headers(stream, %{"x-request-id" => "from-header"})
      GRPC.Server.set_trailers(stream, %{"x-request-id" => "from-trailer"})
      %Helloworld.HelloReply{message: "ok"}
    end

    def say_hello(_req, _stream),
      do: raise(GRPC.RPCError, status: :invalid_argument, message: "bad")
  end

  test "an RPC error preserves a header and trailer with the same name" do
    run_server(Server, fn port ->
      {headers, trailers} = call(port, "error")

      assert {"x-request-id", "from-header"} in headers
      assert {"x-request-id", "from-trailer"} in trailers
      assert {"grpc-status", "3"} in trailers
      refute List.keymember?(headers, "grpc-status", 0)
    end)
  end

  test "a successful reply preserves both values" do
    run_server(Server, fn port ->
      {headers, trailers} = call(port, "success")

      assert {"x-request-id", "from-header"} in headers
      assert {"x-request-id", "from-trailer"} in trailers
      assert {"grpc-status", "0"} in trailers
    end)
  end

  test "an error without custom headers remains trailers-only" do
    run_server(Server, fn port ->
      {headers, trailers} = call(port, "plain-error")

      assert {"grpc-status", "3"} in headers
      assert trailers == []
    end)
  end

  defp call(port, name) do
    {:ok, conn} = :gun.open(~c"localhost", port, %{protocols: [:http2]})
    on_exit(fn -> :gun.close(conn) end)
    {:ok, :http2} = :gun.await_up(conn, 5_000)

    request = Protobuf.encode(%Helloworld.HelloRequest{name: name})
    body = <<0, byte_size(request)::32, request::binary>>

    headers = [{"content-type", "application/grpc+proto"}, {"te", "trailers"}]
    ref = :gun.post(conn, "/helloworld.Greeter/SayHello", headers, body)

    case :gun.await(conn, ref, 5_000) do
      {:response, :fin, 200, headers} -> {headers, []}
      {:response, :nofin, 200, headers} -> {headers, await_trailers(conn, ref)}
    end
  end

  defp await_trailers(conn, ref) do
    case :gun.await(conn, ref, 5_000) do
      {:data, :nofin, _data} -> await_trailers(conn, ref)
      {:trailers, trailers} -> trailers
    end
  end
end
