defmodule GRPC.Integration.ClientUnaryCancelHandleTest do
  use GRPC.Integration.TestCase, async: false

  alias GRPC.Client.Adapters.{Gun, Mint}

  @cancelled GRPC.Status.cancelled()
  @wait 3_000

  defmodule HelloServer do
    use GRPC.Server, service: Helloworld.Greeter.Service

    def say_hello(%{name: "echo"}, _stream) do
      %Helloworld.HelloReply{message: "Hello, echo"}
    end

    def say_hello(_request, _stream) do
      send(Application.fetch_env!(:grpc, :unary_cancel_handle_test_pid), {:handler, self()})
      Process.sleep(:infinity)
    end
  end

  defmodule FailedMintConnection do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:request, _, _, _, _, _}, _from, test_pid) do
      send(test_pid, :failed_mint_request)
      {:reply, {:error, :closed}, test_pid}
    end
  end

  setup do
    Application.put_env(:grpc, :unary_cancel_handle_test_pid, self())
    on_exit(fn -> Application.delete_env(:grpc, :unary_cancel_handle_test_pid) end)
  end

  for adapter <- [Gun, Mint] do
    test "#{inspect(adapter)} completes an ordinary unary call" do
      run_server(HelloServer, fn port ->
        {:ok, channel} = GRPC.Stub.connect("localhost:#{port}", adapter: unquote(adapter))

        assert {:ok, %Helloworld.HelloReply{message: "Hello, echo"}} =
                 Helloworld.Greeter.Stub.say_hello(
                   channel,
                   %Helloworld.HelloRequest{name: "echo"}
                 )
      end)
    end

    test "#{inspect(adapter)} cancels an in-flight unary call through a handle" do
      run_server(HelloServer, fn port ->
        {:ok, channel} = GRPC.Stub.connect("localhost:#{port}", adapter: unquote(adapter))
        handle = apply(GRPC.Stub, :new_cancel_handle, [])

        caller =
          Task.async(fn ->
            Helloworld.Greeter.Stub.say_hello(
              channel,
              %Helloworld.HelloRequest{name: "wait"},
              cancel: handle
            )
          end)

        assert_receive {:handler, handler}, @wait
        ref = Process.monitor(handler)

        assert :ok = GRPC.Stub.cancel(handle)
        assert {:error, %GRPC.RPCError{status: @cancelled}} = Task.await(caller, @wait)
        assert_receive {:DOWN, ^ref, :process, ^handler, _reason}, @wait
      end)
    end
  end

  test "a pre-cancelled Mint handle does not crash when sending fails" do
    connection_pid = start_supervised!({FailedMintConnection, self()})

    channel = %GRPC.Channel{
      ref: make_ref(),
      adapter: Mint,
      adapter_payload: %{conn_pid: connection_pid},
      host: "localhost",
      port: 1,
      scheme: "http"
    }

    handle = apply(GRPC.Stub, :new_cancel_handle, [])
    assert :ok = GRPC.Stub.cancel(handle)

    assert {:error, %GRPC.RPCError{status: @cancelled}} =
             Helloworld.Greeter.Stub.say_hello(
               channel,
               %Helloworld.HelloRequest{name: "echo"},
               cancel: handle
             )

    assert_receive :failed_mint_request
  end
end
