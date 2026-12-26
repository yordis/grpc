defmodule GRPC.Client.ReplyDecoder do
  @moduledoc false

  def decode(codec, message, response_module) do
    {:ok, codec.decode(message, response_module)}
  rescue
    _ -> {:error, GRPC.RPCError.exception(GRPC.Status.internal(), "Failed to decode response")}
  end
end
