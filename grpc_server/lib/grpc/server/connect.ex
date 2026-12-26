defmodule GRPC.Server.Connect do
  @moduledoc false
  # The parts of the Connect protocol (https://connectrpc.com/docs/protocol) that do not
  # depend on the HTTP server: content types, error codes and the error and end-of-stream
  # JSON.

  alias GRPC.RPCError

  @type_prefix "type.googleapis.com/"

  @code_names ~w(
    ok canceled unknown invalid_argument deadline_exceeded not_found already_exists
    permission_denied resource_exhausted failed_precondition aborted out_of_range
    unimplemented internal unavailable data_loss unauthenticated
  )

  # The HTTP status of an error, by gRPC status code.
  # https://connectrpc.com/docs/protocol#error-codes
  @http_statuses %{
    1 => 499,
    2 => 500,
    3 => 400,
    4 => 504,
    5 => 404,
    6 => 409,
    7 => 403,
    8 => 429,
    9 => 400,
    10 => 409,
    11 => 400,
    12 => 501,
    13 => 500,
    14 => 503,
    15 => 500,
    16 => 401
  }

  @doc """
  The Connect name of a gRPC status code, such as `"not_found"` for 5.
  """
  def code_name(status) when status in 0..16, do: Enum.at(@code_names, status)
  def code_name(_status), do: "unknown"

  @doc """
  The HTTP status that a unary response with this gRPC status code carries.
  """
  def http_status(status), do: Map.get(@http_statuses, status, 500)

  @doc """
  The status line of a unary response with this gRPC status code, as cowboy takes it.

  Cowboy has no reason phrase for 499, so HTTP/1.1 would fail to write it as a bare integer.
  """
  def status_line(status) do
    case http_status(status) do
      499 -> "499 Client Closed Request"
      http_status -> http_status
    end
  end

  @doc """
  Reads a request or response content type.

  Gives `{:unary, codec_name}` for `application/proto` and `application/json`,
  `{:stream, codec_name}` for `application/connect+proto` and `application/connect+json`,
  and `:error` for anything else. A JSON `charset` parameter must name UTF-8.
  """
  def parse_content_type(content_type) when is_binary(content_type) do
    [media_type | parameters] = String.split(content_type, ";")

    result =
      case media_type |> String.trim() |> String.downcase() do
        "application/proto" -> {:unary, "proto"}
        "application/json" -> {:unary, "json"}
        "application/connect+" <> codec when codec in ["proto", "json"] -> {:stream, codec}
        _ -> :error
      end

    if match?({_, "json"}, result) and not valid_json_charset?(parameters),
      do: :error,
      else: result
  end

  def parse_content_type(_content_type), do: :error

  defp valid_json_charset?(parameters) do
    Enum.all?(parameters, fn parameter ->
      case String.split(parameter, "=", parts: 2) do
        [name, value] ->
          String.downcase(String.trim(name)) != "charset" or
            value |> String.trim() |> String.trim(~s(")) |> String.downcase() == "utf-8"

        [name] ->
          String.downcase(String.trim(name)) != "charset"
      end
    end)
  end

  @doc """
  Whether the request of a stream uses the enveloped, streaming form of the protocol.
  """
  def streaming?(%{http_request_headers: headers}) do
    match?({:stream, _}, parse_content_type(Map.get(headers, "content-type")))
  end

  @doc """
  The compressor for the response: the first of the codings the client accepts that the
  server has, or `nil`. A stream names them in `Connect-Accept-Encoding`, a unary call in
  `Accept-Encoding`.
  """
  def response_compressor(%{http_request_headers: headers, server: server} = stream) do
    header = if streaming?(stream), do: "connect-accept-encoding", else: "accept-encoding"

    accepted =
      headers
      |> Map.get(header, "")
      |> String.split(",")
      |> Enum.map(&(&1 |> String.split(";") |> hd() |> String.trim()))

    compressors = server.__meta__(:compressors)

    Enum.find_value(accepted, fn name -> Enum.find(compressors, &(&1.name() == name)) end)
  end

  @doc """
  Reads the query of a GET call: `encoding` and `compression` name the codec and
  compression, `message` holds the request and `base64` says how it is written.

  Gives `{:ok, params}`, with the keys as strings, or `:error` when the query does not
  hold a Connect call, which needs `encoding=proto|json`.
  """
  def parse_get_query(query) when is_binary(query) do
    params = URI.decode_query(query)

    case params do
      %{"encoding" => codec} when codec in ["proto", "json"] -> {:ok, params}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  def parse_get_query(_query), do: :error

  @doc """
  The request message of a GET call, as sent, before decompression.
  """
  def get_message(query) do
    with {:ok, params} <- parse_get_query(query) do
      message = Map.get(params, "message", "")

      if Map.get(params, "base64") == "1" do
        decode_base64(message)
      else
        {:ok, message}
      end
    else
      :error -> {:error, RPCError.exception(:invalid_argument, "invalid query")}
    end
  end

  # The base64 is the URL-safe form, with or without padding.
  defp decode_base64(message) do
    message
    |> String.replace("+", "-")
    |> String.replace("/", "_")
    |> String.trim_trailing("=")
    |> Base.url_decode64(padding: false)
    |> case do
      {:ok, _} = ok -> ok
      :error -> {:error, RPCError.exception(:invalid_argument, "message is not valid base64")}
    end
  end

  @doc """
  The last message of a stream: the error, if any, and the trailers as metadata.
  """
  def end_stream_body(error, trailers) do
    metadata =
      Map.new(trailers, fn {name, value} -> {name, List.wrap(value)} end)

    %{}
    |> then(fn map -> if error, do: Map.put(map, "error", error_map(error)), else: map end)
    |> then(fn map -> if metadata == %{}, do: map, else: Map.put(map, "metadata", metadata) end)
    |> Jason.encode_to_iodata!()
  end

  @doc """
  The content type of a response.
  """
  def content_type(streaming?, codec_name)
  def content_type(false, codec_name), do: "application/#{codec_name}"
  def content_type(true, codec_name), do: "application/connect+#{codec_name}"

  @doc """
  The body of the response to a failed unary call.
  """
  def error_body(%RPCError{} = error) do
    error |> error_map() |> Jason.encode_to_iodata!()
  end

  @doc """
  The JSON for an error, in a unary response body and in the end of a stream.
  """
  def error_map(%RPCError{status: status, message: message, details: details}) do
    %{"code" => code_name(status)}
    |> put_present("message", message)
    |> put_present("details", Enum.map(details || [], &detail/1))
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp detail(%{type_url: type_url, value: value}) do
    %{
      "type" => String.replace_prefix(type_url, @type_prefix, ""),
      "value" => Base.encode64(value, padding: false)
    }
  end
end
