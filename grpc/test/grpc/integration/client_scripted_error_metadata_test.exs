defmodule GRPC.Integration.ClientScriptedErrorMetadataTest do
  use ExUnit.Case, async: true

  alias GRPC.Client.Adapters.{Gun, Mint}
  alias GRPC.Integration.ScriptedH2Server

  @not_found GRPC.Status.not_found()
  @both [return_headers: true, return_error_metadata: true]

  @ok_headers [
    {":status", "200"},
    {"content-type", "application/grpc"},
    {"x-custom-header", "from-headers"}
  ]

  @error_trailers [
    {"grpc-status", "5"},
    {"grpc-message", "gone"},
    {"x-custom-trailer", "from-trailers"}
  ]

  defp connect(port, adapter) do
    channel = ScriptedH2Server.connect(port, adapter)
    channel
  end

  defp stream_error(result) do
    case result do
      {:error, error, metadata} ->
        {error, metadata}

      {:ok, replies, _headers} ->
        Enum.find_value(replies, fn
          {:error, error, metadata} -> {error, metadata}
          _ -> nil
        end)
    end
  end

  for adapter <- [Gun, Mint] do
    describe "with the #{inspect(adapter)} adapter" do
      @describetag adapter: adapter

      test "a unary error carries the response headers and the trailers", %{adapter: adapter} do
        port =
          ScriptedH2Server.start([{:headers, @ok_headers}, {:headers, @error_trailers, :fin}])

        channel = connect(port, adapter)

        assert {:error, %GRPC.RPCError{} = error, %GRPC.Client.ErrorMetadata{} = metadata} =
                 Helloworld.Greeter.Stub.say_hello(
                   channel,
                   %Helloworld.HelloRequest{name: "x"},
                   @both
                 )

        assert error.status == @not_found
        assert metadata.headers["x-custom-header"] == "from-headers"
        assert metadata.trailers["x-custom-trailer"] == "from-trailers"
      end

      test "a trailers-only unary error carries the trailers", %{adapter: adapter} do
        port =
          ScriptedH2Server.start([
            {:headers,
             [{":status", "200"}, {"content-type", "application/grpc"}] ++ @error_trailers, :fin}
          ])

        channel = connect(port, adapter)

        assert {:error, %GRPC.RPCError{} = error, %GRPC.Client.ErrorMetadata{} = metadata} =
                 Helloworld.Greeter.Stub.say_hello(
                   channel,
                   %Helloworld.HelloRequest{name: "x"},
                   @both
                 )

        assert error.status == @not_found
        assert metadata.headers == %{}
        assert metadata.trailers["x-custom-trailer"] == "from-trailers"
      end

      test "a server stream error carries the response headers and the trailers",
           %{adapter: adapter} do
        port =
          ScriptedH2Server.start([{:headers, @ok_headers}, {:headers, @error_trailers, :fin}])

        channel = connect(port, adapter)

        {error, metadata} =
          stream_error(
            Routeguide.RouteGuide.Stub.list_features(channel, %Routeguide.Rectangle{}, @both)
          )

        assert %GRPC.RPCError{status: @not_found} = error
        assert metadata.headers["x-custom-header"] == "from-headers"
        assert metadata.trailers["x-custom-trailer"] == "from-trailers"
      end

      test "an error has no headers or trailers when the server sent none", %{adapter: adapter} do
        port = ScriptedH2Server.start([{:headers, [{":status", "503"}], :fin}])
        channel = connect(port, adapter)

        assert {:error, %GRPC.RPCError{} = error} =
                 Helloworld.Greeter.Stub.say_hello(
                   channel,
                   %Helloworld.HelloRequest{name: "x"},
                   @both
                 )

        assert error.headers == nil
        assert error.trailers == nil
      end
    end
  end
end
