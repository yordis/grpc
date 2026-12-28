defmodule GRPC.Server.StreamTotalBodyTest do
  use ExUnit.Case, async: false

  @four_mib 4 * 1024 * 1024
  @frame_padding_bytes 1_000

  defmodule RouteServer do
    use GRPC.Server, service: Routeguide.RouteGuide.Service

    def record_route(req_enum, _stream) do
      %Routeguide.RouteSummary{point_count: Enum.count(req_enum)}
    end

    def route_chat(req_enum, stream) do
      Enum.each(req_enum, &GRPC.Server.send_reply(stream, &1))
    end
  end

  # An unknown field is skipped by the decoder, so this is a valid message of either type.
  defp frame(padding_bytes) do
    padding = String.duplicate("x", padding_bytes)
    length = IO.iodata_to_binary(Protobuf.Wire.Varint.encode(byte_size(padding)))
    message = <<122>> <> length <> padding
    <<0, byte_size(message)::32, message::binary>>
  end

  defp run_server(opts, func) do
    {:ok, _pid, port} =
      start_supervised(%{
        id: {GRPC.Server, System.unique_integer([:positive])},
        start: {GRPC.Server, :start, [RouteServer, 0, opts]},
        type: :worker,
        restart: :permanent,
        shutdown: 500
      })

    try do
      func.(port)
    after
      GRPC.Server.stop(RouteServer)
    end
  end

  defp record_route_status(port, count, method, padding_bytes) do
    {:ok, conn} = :gun.open(~c"localhost", port, %{protocols: [:http2]})
    {:ok, :http2} = :gun.await_up(conn, 5_000)

    ref =
      :gun.post(conn, "/routeguide.RouteGuide/" <> method, [
        {"content-type", "application/grpc+proto"},
        {"te", "trailers"}
      ])

    frame = frame(padding_bytes)

    if count > 1 do
      for _ <- 1..(count - 1) do
        :gun.data(conn, ref, :nofin, frame)
      end
    end

    :gun.data(conn, ref, :fin, frame)

    status = await_status(conn, ref)
    :gun.close(conn)
    status
  end

  defp await_status(conn, ref) do
    case :gun.await(conn, ref, 20_000) do
      {:response, :fin, _status, headers} -> status_of(headers)
      {:response, :nofin, _status, headers} -> status_of(headers) || await_status(conn, ref)
      {:data, _fin, _data} -> await_status(conn, ref)
      {:trailers, trailers} -> status_of(trailers)
      {:error, reason} -> flunk("gun error: #{inspect(reason)}")
    end
  end

  defp status_of(headers) do
    case List.keyfind(headers, "grpc-status", 0) do
      {_, status} -> status
      nil -> nil
    end
  end

  test "a client stream of small messages totalling over 4 MiB is accepted by default" do
    count = div(@four_mib, byte_size(frame(@frame_padding_bytes))) * 2

    run_server([], fn port ->
      assert "0" = record_route_status(port, count, "RecordRoute", @frame_padding_bytes)
    end)
  end

  test "a bidirectional stream of small messages totalling over 4 MiB is accepted by default" do
    count = div(@four_mib, byte_size(frame(@frame_padding_bytes))) * 2

    run_server([], fn port ->
      assert "0" = record_route_status(port, count, "RouteChat", @frame_padding_bytes)
    end)
  end

  test "an explicit :max_body_size rejects one oversized message" do
    ExUnit.CaptureLog.capture_log(fn ->
      run_server([max_body_size: @four_mib], fn port ->
        assert "8" = record_route_status(port, 1, "RecordRoute", @four_mib)
      end)
    end)
  end

  test "an explicit :max_body_size still caps the total of a client stream" do
    count = div(@four_mib, byte_size(frame(@frame_padding_bytes))) * 2

    ExUnit.CaptureLog.capture_log(fn ->
      run_server([max_body_size: @four_mib], fn port ->
        assert "8" = record_route_status(port, count, "RecordRoute", @frame_padding_bytes)
      end)
    end)
  end
end
