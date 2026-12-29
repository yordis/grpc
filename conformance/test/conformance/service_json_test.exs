defmodule Conformance.ServiceJSONTest do
  use ExUnit.Case, async: true

  alias Connectrpc.Conformance.V1.{
    BidiStreamRequest,
    ClientStreamRequest,
    IdempotentUnaryRequest,
    ServerStreamRequest,
    UnaryRequest
  }

  defmodule Adapter do
    def get_headers(_payload), do: []
  end

  test "JSON unary requests become Protobuf messages before the handler uses them" do
    for {method, request_module} <- [
          {:unary, UnaryRequest},
          {:idempotent_unary, IdempotentUnaryRequest}
        ] do
      request = GRPC.Codec.JSON.decode(~s({"requestData":"YQ=="}), request_module)
      response = apply(Conformance.Service, method, [request, stream()])

      assert [packed] = response.payload.request_info.requests
      assert request_module.decode(packed.value).request_data == "a"
    end
  end

  test "JSON client stream requests become Protobuf messages" do
    request = GRPC.Codec.JSON.decode(~s({"requestData":"YQ=="}), ClientStreamRequest)
    response = Conformance.Service.client_stream([request], stream())

    assert [packed] = response.payload.request_info.requests
    assert ClientStreamRequest.decode(packed.value).request_data == "a"
  end

  test "JSON server and bidi stream requests are accepted" do
    server_request = GRPC.Codec.JSON.decode("{}", ServerStreamRequest)
    bidi_request = GRPC.Codec.JSON.decode("{}", BidiStreamRequest)

    assert :ok = Conformance.Service.server_stream(server_request, stream())
    assert :ok = Conformance.Service.bidi_stream([bidi_request], stream())
  end

  defp stream, do: %GRPC.Server.Stream{adapter: Adapter}
end
