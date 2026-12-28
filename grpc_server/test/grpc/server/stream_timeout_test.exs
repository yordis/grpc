defmodule GRPC.Server.StreamTimeoutTest do
  use GRPC.Integration.TestCase, async: false

  defmodule HelloServer do
    use GRPC.Server, service: Helloworld.Greeter.Service

    def say_hello(%Helloworld.HelloRequest{name: "control"}, stream) do
      %Helloworld.HelloReply{message: inspect(GRPC.Server.Stream.remaining_ms(stream))}
    end

    def say_hello(_request, stream) do
      %Helloworld.HelloReply{message: inspect(GRPC.Server.Stream.timeout_ms(stream))}
    end
  end

  for {content_type, protocol} <- [
        {"application/grpc", :http2},
        {"application/grpc-web+proto", :http}
      ] do
    test "#{content_type} exposes the timeout sent by the client" do
      run_server(HelloServer, fn port ->
        assert request(
                 port,
                 unquote(protocol),
                 unquote(content_type),
                 [{"grpc-timeout", "5S"}],
                 "test"
               ) ==
                 "5000"
      end)
    end

    test "#{content_type} exposes no timeout when the client sends none" do
      run_server(HelloServer, fn port ->
        assert request(port, unquote(protocol), unquote(content_type), [], "test") == "nil"
      end)
    end

    test "#{content_type} serves a request without a timeout" do
      run_server(HelloServer, fn port ->
        assert request(port, unquote(protocol), unquote(content_type), [], "control") ==
                 ":infinity"
      end)
    end
  end

  defp request(port, protocol, content_type, extra_headers, name) do
    {:ok, conn} = :gun.open(~c"localhost", port, %{protocols: [protocol], retry: 0})
    on_exit(fn -> :gun.close(conn) end)
    {:ok, ^protocol} = :gun.await_up(conn, 5_000)

    payload = Protobuf.encode(%Helloworld.HelloRequest{name: name})
    body = <<0, byte_size(payload)::32, payload::binary>>
    headers = [{"content-type", content_type} | extra_headers]
    ref = :gun.post(conn, "/helloworld.Greeter/SayHello", headers, body)

    assert {:response, :nofin, 200, _headers} = :gun.await(conn, ref, 3_000)

    reply_body =
      case :gun.await_body(conn, ref, 3_000) do
        {:ok, body, trailers} ->
          assert {"grpc-status", "0"} in trailers
          body

        {:ok, body} ->
          body
      end

    assert <<0, size::32, reply::binary-size(size), _rest::binary>> = reply_body
    Protobuf.decode(reply, Helloworld.HelloReply).message
  end
end
