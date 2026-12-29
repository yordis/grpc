defmodule GRPC.Server.Adapters.Cowboy.DeadlineAfterReplyTest do
  use GRPC.Integration.TestCase, async: true

  @abort [:grpc, :server, :rpc, :abort]

  defmodule Server do
    use GRPC.Server, service: Helloworld.Greeter.Service

    def say_hello(_request, stream) do
      stream
      |> GRPC.Server.send_reply(%Helloworld.HelloReply{message: "ok"})
      |> GRPC.Server.send_trailers(%{"grpc-status" => "0"})

      send(:persistent_term.get({__MODULE__, :test_pid}), {:rpc_holding, self()})
      Process.sleep(:infinity)
    end
  end

  setup do
    :persistent_term.put({Server, :test_pid}, self())
    on_exit(fn -> :persistent_term.erase({Server, :test_pid}) end)
  end

  test "a completed HTTP/2 reply leaves its RPC running until the client disconnects" do
    run_server(Server, fn port ->
      {conn, ref} = request(port, [])

      try do
        assert await_status(conn, ref) == "0"
        assert_receive {:rpc_holding, rpc_pid}
        assert Process.alive?(rpc_pid)
      after
        :gun.close(conn)
      end
    end)
  end

  test "a completed HTTP/2 reply is not aborted when its deadline passes" do
    attach_events([@abort])

    run_server(Server, fn port ->
      {conn, ref} = request(port, [{"grpc-timeout", "2000m"}])

      try do
        assert await_status(conn, ref) == "0"
        assert_receive {:rpc_holding, rpc_pid}
        assert Process.alive?(rpc_pid)

        refute_receive {@abort, _, %{reason: :timeout, server: Server}}, 2_300
        assert Process.alive?(rpc_pid)
      after
        :gun.close(conn)
      end
    end)
  end

  defp request(port, extra_headers) do
    {:ok, conn} = :gun.open(~c"localhost", port, %{protocols: [:http2]})
    {:ok, :http2} = :gun.await_up(conn, 5_000)

    message = Protobuf.encode(%Helloworld.HelloRequest{name: "test"})
    body = <<0, byte_size(message)::32, message::binary>>
    headers = extra_headers ++ [{"content-type", "application/grpc+proto"}, {"te", "trailers"}]
    ref = :gun.post(conn, "/helloworld.Greeter/SayHello", headers, body)
    {conn, ref}
  end

  defp await_status(conn, ref) do
    case :gun.await(conn, ref, 5_000) do
      {:response, :nofin, 200, _headers} -> await_status(conn, ref)
      {:data, :nofin, _body} -> await_status(conn, ref)
      {:trailers, trailers} -> List.keyfind(trailers, "grpc-status", 0) |> elem(1)
      other -> flunk("unexpected HTTP/2 response: #{inspect(other)}")
    end
  end

  alias GRPC.Server.Adapters.Cowboy.Handler

  defmodule HelloServer do
    use GRPC.Server, service: Helloworld.Greeter.Service

    def say_hello(_req, _stream), do: %Helloworld.HelloReply{message: "ok"}
  end

  defp req do
    %{
      pid: self(),
      streamid: 1,
      method: "POST",
      version: :"HTTP/2",
      headers: %{},
      ref: :test,
      scheme: "http",
      host: "localhost",
      port: 80,
      path: "/helloworld.Greeter/SayHello",
      qs: ""
    }
  end

  defp state(access_mode, content_type, timer) do
    rpc_pid = spawn(fn -> Process.sleep(:infinity) end)

    %Handler.State{
      opts: %{},
      server: HelloServer,
      pid: rpc_pid,
      endpoint: nil,
      route: "/helloworld.Greeter/SayHello",
      started_at: System.monotonic_time(),
      stream: %GRPC.Server.Stream{
        server: HelloServer,
        http_request_headers: %{"content-type" => content_type},
        access_mode: access_mode
      },
      access_mode: access_mode,
      handling_timer: timer,
      exception_log_filter: nil
    }
  end

  defp timer, do: Process.send_after(self(), :never, 60_000)

  defp responses do
    receive do
      {{_pid, 1}, {:response, status, _headers, _body}} -> [status | responses()]
    after
      0 -> []
    end
  end

  describe "a Connect unary call" do
    test "does not reply twice when the deadline fires after the reply" do
      state = state(:connectrpc, "application/proto", timer())

      {:ok, req, state} = Handler.info({:stream_body, "x", [], :nofin, false}, req(), state)
      {:ok, req, state} = Handler.info({:stream_trailers, %{}}, req, state)
      assert [200] = responses()

      assert {:ok, _req, _state} = Handler.info({:handling_timeout, self()}, req, state)
      assert [] = responses()
    end

    test "cancels the deadline timer when the reply completes" do
      timer = timer()
      state = state(:connectrpc, "application/proto", timer)

      {:ok, req, state} = Handler.info({:stream_body, "x", [], :nofin, false}, req(), state)
      {:ok, _req, _state} = Handler.info({:stream_trailers, %{}}, req, state)

      assert Process.read_timer(timer) == false
    end
  end

  describe "a gRPC call" do
    test "cancels the deadline timer when the reply completes" do
      timer = timer()
      state = state(:grpc, "application/grpc", timer)

      {:ok, _req, _state} = Handler.info({:stream_trailers, %{}}, req(), state)

      assert Process.read_timer(timer) == false
    end

    test "ignores a deadline that fires after the reply" do
      state = state(:grpc, "application/grpc", timer())

      {:ok, req, state} = Handler.info({:stream_trailers, %{}}, req(), state)

      assert {:ok, _req, _state} = Handler.info({:handling_timeout, self()}, req, state)
    end
  end
end
