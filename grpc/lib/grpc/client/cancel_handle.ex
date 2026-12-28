defmodule GRPC.Client.CancelHandle do
  @moduledoc """
  A handle for cancelling an in-flight unary call from another process.

  Create one with `GRPC.Stub.new_cancel_handle/0`, pass it as the call's `:cancel`
  option, and pass it to `GRPC.Stub.cancel/1` to cancel the call.
  """

  @table __MODULE__

  @enforce_keys [:ref, :flag]
  defstruct [:ref, :flag]

  @type t :: %__MODULE__{ref: reference(), flag: :atomics.atomics_ref()}

  @doc false
  def table, do: @table

  @doc false
  def new, do: %__MODULE__{ref: make_ref(), flag: :atomics.new(1, [])}

  @doc false
  def canceled?(%__MODULE__{flag: flag}), do: :atomics.get(flag, 1) == 1

  @doc false
  def register(%__MODULE__{ref: ref} = handle, stream) do
    :ets.insert(@table, {ref, stream})

    if canceled?(handle) do
      reset(stream)
    end

    :ok
  end

  @doc false
  def unregister(%__MODULE__{ref: ref}) do
    :ets.delete(@table, ref)
    :ok
  end

  @doc false
  def cancel(%__MODULE__{ref: ref, flag: flag}) do
    :atomics.put(flag, 1, 1)

    case :ets.lookup(@table, ref) do
      [{^ref, stream}] -> reset(stream)
      [] -> :ok
    end
  end

  defp reset(%{channel: %{adapter: adapter}} = stream) do
    adapter.cancel(stream)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defmodule Table do
    @moduledoc false
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(nil) do
      :ets.new(GRPC.Client.CancelHandle.table(), [:named_table, :public, :set])
      {:ok, nil}
    end
  end
end
