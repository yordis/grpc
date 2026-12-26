if Code.ensure_loaded?(Mint.HTTP) do
  defmodule GRPC.Client.Adapters.Mint.ConnectionProcess do
    @moduledoc false

    #  This module is responsible for managing a connection with a gRPC server.
    #  It's also responsible for managing requests, which also includes checks for the
    #  connection/request window size, splitting a given payload into appropriate sized chunks
    #  and streaming those to the server using an internal queue.

    use GenServer

    alias GRPC.Client.Adapter
    alias GRPC.Client.HTTP1Lanes
    alias GRPC.Client.Adapters.Mint.ConnectionProcess.State
    alias GRPC.Client.Adapters.Mint.StreamResponseProcess
    alias GRPC.Client.Telemetry

    require Logger
    require State

    @connection_closed_error GRPC.RPCError.exception(
                               GRPC.Status.unavailable(),
                               "the connection is closed"
                             )
    @request_cancelled_error GRPC.RPCError.exception(
                               GRPC.Status.cancelled(),
                               "the request was cancelled"
                             )
    @goaway_error GRPC.RPCError.exception(
                    GRPC.Status.unavailable(),
                    "the server is closing the connection, so the request body cannot be sent"
                  )
    @stream_response_dead_event [:grpc, :client, :mint, :stream_response, :dead]
    @reconnect_stop_event [:grpc, :client, :mint, :reconnect, :stop]
    @reconnect_error_event [:grpc, :client, :mint, :reconnect, :error]
    @reconnect_exhausted_event [:grpc, :client, :mint, :reconnect, :exhausted]
    @mint_default_connect_timeout 30_000

    @doc """
    Starts and link connection process
    """
    def start_link(scheme, host, port, opts \\ []) do
      opts = Keyword.put(opts, :parent, self())
      GenServer.start_link(__MODULE__, {scheme, host, port, opts})
    end

    @doc """
    Sends a request to the connected server.

    If the call exits (the connection process is busy past the call timeout, or
    dead), the exit reason has the headers and body replaced with `:redacted`.

    ## Options

      * :stream_response_pid (required) - the process to where send the responses coming from the connection will be sent to be processed
    """
    def request(pid, method, path, headers, body, opts \\ []) do
      request = {:request, method, path, headers, body, opts}

      case Adapter.call(pid, request) do
        {:busy, spec} ->
          case request_on_lane(pid, spec, request) do
            :retry -> request(pid, method, path, headers, body, opts)
            reply -> reply
          end

        reply ->
          reply
      end
    end

    # HTTP/1.1 carries one request at a time on a connection. A call that finds the
    # connection busy gets a connection of its own, for that one call. The reply
    # carries the pid that holds the request, and the body, cancel and deadline
    # calls go to it.
    defp request_on_lane(pid, {scheme, host, port, connect_opts}, request) do
      lane_opts = connect_opts |> Keyword.delete(:parent) |> Keyword.put(:lane?, true)

      {:request, _method, _path, _headers, _body, request_opts} = request

      with {:ok, token} <-
             HTTP1Lanes.acquire(pid,
               deadline: request_opts[:deadline],
               cancel: request_opts[:cancel]
             ) do
        case GenServer.start(__MODULE__, {scheme, host, port, lane_opts}) do
          {:ok, lane} ->
            try do
              with :ok <- HTTP1Lanes.attach(pid, token, lane),
                   {:ok, response} <- Adapter.call(lane, request) do
                {:ok, Map.put(response, :conn_pid, lane)}
              else
                error ->
                  stop_lane(lane)
                  error
              end
            catch
              :exit, reason ->
                stop_lane(lane)
                :erlang.raise(:exit, reason, __STACKTRACE__)
            end

          {:error, reason} ->
            HTTP1Lanes.release(pid, token)
            {:error, reason}
        end
      end
    end

    defp stop_lane(lane) do
      GenServer.stop(lane, :normal, 1_000)
    catch
      :exit, _reason -> :ok
    end

    @doc """
    Closes the given connection.

    Returns `:ok` before the socket is closed. All exits are caught, so a
    connection process that is dead or does not reply in 5 seconds also gives
    `:ok`. A busy process still stops when it reads the message.
    """
    def disconnect(pid) do
      GenServer.call(pid, :disconnect)
    catch
      :exit, _reason -> :ok
    end

    @doc """
    Streams a chunk of the request body on the connection or signals the end of the body.
    """
    def stream_request_body(pid, request_ref, body) do
      Adapter.call(pid, {:stream_body, request_ref, body})
    end

    @doc """
    cancels an open request request

    `timeout` bounds the wait for the connection process to acknowledge the
    cancellation, for callers that are already past a deadline of their own.
    """
    def cancel(pid, request_ref, timeout \\ 5_000) do
      GenServer.call(pid, {:cancel_request, request_ref}, timeout)
    end

    ## Callbacks

    @impl true
    def init({scheme, host, port, opts}) do
      {retry, opts} = Keyword.pop(opts, :retry, 0)
      {notify_drain, opts} = Keyword.pop(opts, :notify_drain, false)
      {metadata, opts} = Keyword.pop(opts, :grpc_transport_metadata, %{})
      metadata = Map.put(metadata, :transport_ref, self())
      {lane?, opts} = Keyword.pop(opts, :lane?, false)
      {max_http1, opts} = Keyword.pop(opts, :http1_max_connections)
      unless lane?, do: Telemetry.execute(:started, %{generation: 0, active_streams: 0}, metadata)
      {keepalive_opts, opts} = Keyword.split(opts, [:keepalive, :keepalive_tolerance])

      case connect(scheme, host, port, opts) do
        {:ok, conn} ->
          state_opts = [
            parent: opts[:parent],
            scheme: scheme,
            host: host,
            port: port,
            connect_opts: opts,
            retry: retry,
            notify_drain: notify_drain,
            telemetry_metadata: metadata,
            lane?: lane?,
            http1_max_connections: max_http1
          ]

          unless lane? do
            Telemetry.execute(:connected, %{generation: 1}, Map.put(metadata, :reconnect, false))
          end

          {:ok,
           conn
           |> State.new(state_opts ++ keepalive_opts)
           |> observe_settings()
           |> schedule_keepalive()}

        {:error, reason} ->
          Logger.error(
            "unable to establish a connection to #{scheme}://#{host}:#{port}. reason: #{inspect(reason)}"
          )

          unless lane?, do: connect_failed(metadata, reason)
          {:stop, reason}
      end
    catch
      :exit, reason ->
        Logger.error(
          "unable to establish a connection to #{scheme}://#{host}:#{port}. reason: #{inspect(reason)}"
        )

        metadata = Map.put(opts[:grpc_transport_metadata] || %{}, :transport_ref, self())
        unless opts[:lane?], do: connect_failed(metadata, reason)
        {:stop, reason}
    end

    @impl true
    def handle_call({:give_up, tag}, _from, state),
      do: {:reply, :ok, %{state | lanes: HTTP1Lanes.give_up(state.lanes, tag)}}

    def handle_call({:attach_lane, token, lane}, _from, state) do
      case HTTP1Lanes.attach_lane(state.lanes, token, lane) do
        {:ok, lanes} ->
          {:reply, :ok, %{state | lanes: lanes}}

        {:error, lanes} ->
          {:reply,
           {:error,
            GRPC.RPCError.exception(
              GRPC.Status.unavailable(),
              "the HTTP/1.1 connection slot expired"
            )}, %{state | lanes: lanes}}
      end
    end

    def handle_call(:disconnect, from, state) do
      # TODO add a code to if disconnect is brutal we just  stop if is friendly we wait for pending requests
      # :ssl.close/1 can wait up to 5 seconds for the peer, so reply before the close.
      GenServer.reply(from, :ok)
      {:ok, conn} = Mint.HTTP.close(state.conn)
      {:stop, :normal, State.update_conn(state, conn)}
    end

    # The connection was closed on purpose (HTTP/1.1 cannot abandon one request) or by the
    # server while idle. The next call opens it again.
    def handle_call({:request, _, _, _, _, _} = request, from, %{lazy_reconnect: true} = state) do
      case reconnect_for_request(state) do
        {:ok, state} -> handle_call(request, from, state)
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    end

    def handle_call(request, _from, %{lazy_reconnect: true} = state)
        when elem(request, 0) in [:cancel_request, :stream_body] do
      {:reply, :ok, state}
    end

    def handle_call(_request, _from, %{conn: %{state: :closed}} = state) do
      {:reply, {:error, @connection_closed_error}, state}
    end

    def handle_call(
          {:request, _method, _path, _headers, _body, _opts},
          _from,
          %{conn: %Mint.HTTP1{}, lane?: false} = state
        )
        when map_size(state.requests) > 0 do
      {:reply, {:busy, {state.scheme, state.host, state.port, state.connect_opts}}, state}
    end

    def handle_call(
          {:request, method, path, headers, stream_or_nil, opts},
          _from,
          state
        )
        when stream_or_nil in [:stream, nil] do
      case Mint.HTTP.request(state.conn, method, path, headers, stream_or_nil) do
        {:ok, conn, request_ref} ->
          stream_response_pid = opts[:stream_response_pid]
          monitor_ref = if is_pid(stream_response_pid), do: Process.monitor(stream_response_pid)

          new_state =
            state
            |> State.update_conn(conn)
            |> State.put_empty_ref_state(
              request_ref,
              stream_response_pid,
              monitor_ref,
              opts[:protocol]
            )

          emit_streams(new_state)
          {:reply, {:ok, %{request_ref: request_ref}}, new_state}

        {:error, conn, reason} ->
          new_state = State.update_conn(state, conn)
          {:reply, {:error, reason}, new_state, {:continue, :check_connection_status}}
      end
    end

    def handle_call(
          {:request, method, path, headers, body, opts},
          _from,
          state
        ) do
      case Mint.HTTP.request(state.conn, method, path, headers, :stream) do
        {:ok, conn, request_ref} ->
          queue = :queue.in({request_ref, body, nil}, state.request_stream_queue)
          stream_response_pid = opts[:stream_response_pid]
          monitor_ref = if is_pid(stream_response_pid), do: Process.monitor(stream_response_pid)

          new_state =
            state
            |> State.update_conn(conn)
            |> State.update_request_stream_queue(queue)
            |> State.put_empty_ref_state(
              request_ref,
              stream_response_pid,
              monitor_ref,
              opts[:protocol]
            )

          emit_streams(new_state)

          {:reply, {:ok, %{request_ref: request_ref}}, new_state,
           {:continue, :process_request_stream_queue}}

        {:error, conn, reason} ->
          new_state = State.update_conn(state, conn)
          {:reply, {:error, reason}, new_state, {:continue, :check_connection_status}}
      end
    end

    def handle_call({:stream_body, request_ref, :eof}, _from, state) do
      if State.has_request_ref(state, request_ref) do
        case Mint.HTTP.stream_request_body(state.conn, request_ref, :eof) do
          {:ok, conn} ->
            {:reply, :ok, State.update_conn(state, conn)}

          {:error, conn, %Mint.HTTPError{reason: :unknown_request_to_stream}} ->
            {:reply, :ok, State.update_conn(state, conn)}

          {:error, conn, %Mint.HTTPError{reason: :closed_for_writing}} ->
            state = state |> State.update_conn(conn) |> drop_unsendable_stream(request_ref)
            {:reply, {:error, @goaway_error}, state, {:continue, :check_connection_status}}

          {:error, conn, error} ->
            {:reply, {:error, error}, State.update_conn(state, conn),
             {:continue, :check_connection_status}}
        end
      else
        {:reply, :ok, state}
      end
    end

    # A request that was cancelled, or has ended, takes no more body. Queuing it would make
    # the queue processor ask Mint for the window of a request it does not know.
    def handle_call({:stream_body, request_ref, _body}, _from, state)
        when not State.has_request_ref(state, request_ref) do
      {:reply, {:error, @request_cancelled_error}, state}
    end

    def handle_call({:stream_body, request_ref, body}, from, state) do
      queue = :queue.in({request_ref, body, from}, state.request_stream_queue)

      {:noreply, State.update_request_stream_queue(state, queue),
       {:continue, :process_request_stream_queue}}
    end

    def handle_call({:cancel_request, request_ref}, _from, state)
        when State.has_request_ref(state, request_ref) do
      state
      |> State.stream_response_pid(request_ref)
      |> StreamResponseProcess.cancel()

      state = drop_request(state, request_ref)

      case state.conn do
        %Mint.HTTP1{} ->
          {:reply, :ok, reset_request(state, request_ref), {:continue, :check_connection_status}}

        %Mint.HTTP2{} ->
          case Mint.HTTP2.cancel_request(state.conn, request_ref) do
            {:ok, conn} ->
              {:reply, :ok, State.update_conn(state, conn)}

            {:error, conn, error} ->
              {:reply, {:error, error}, State.update_conn(state, conn),
               {:continue, :check_connection_status}}
          end
      end
    end

    def handle_call({:cancel_request, _request_ref}, _from, state) do
      {:reply, :ok, state}
    end

    @impl true
    def handle_cast({:reserve_lane, caller, tag}, state),
      do:
        {:noreply,
         %{state | lanes: HTTP1Lanes.reserve(state.lanes, caller, tag, main_idle?(state))}}

    def handle_cast({:release_lane, token}, state),
      do: {:noreply, %{state | lanes: HTTP1Lanes.free(state.lanes, token)}}

    @impl true
    def handle_info({:lane_expired, ref}, state),
      do: {:noreply, %{state | lanes: HTTP1Lanes.free(state.lanes, ref)}}

    def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
        when is_map_key(state.lanes.monitors, ref),
        do: {:noreply, %{state | lanes: HTTP1Lanes.free(state.lanes, ref)}}

    def handle_info(:reconnect, state) do
      maybe_attempt_reconnect(state)
    end

    def handle_info(:keepalive, state) do
      state
      |> schedule_keepalive()
      |> handle_keepalive()
    end

    def handle_info({:DOWN, monitor_ref, :process, pid, reason}, state) do
      case State.find_request_ref_by_monitor_ref(state, monitor_ref) do
        nil ->
          {:noreply, state}

        request_ref ->
          new_state = cancel_dead_stream(state, request_ref, pid, reason)
          {:noreply, new_state, {:continue, :check_connection_status}}
      end
    end

    def handle_info(message, state) do
      case Mint.HTTP.stream(state.conn, message) do
        :unknown ->
          Logger.debug(fn -> "Received unknown message: " <> inspect(message) end)
          {:noreply, state}

        {:ok, conn, responses} ->
          state =
            state
            |> State.update_conn(conn)
            |> acknowledge_pongs(responses)

          state =
            case state.requests do
              requests when map_size(requests) == 0 ->
                state

              _ ->
                Enum.reduce(responses, state, &route_response/2)
            end

          state = observe_settings(state)
          state |> check_connection_status(nil) |> lane_done()

        {:error, conn, error, _responses} ->
          state = State.update_conn(state, conn)
          check_connection_status(state, error)
      end
    end

    @impl true
    def handle_continue(:check_connection_status, state) do
      state |> check_connection_status(nil) |> lane_done()
    end

    def handle_continue(:process_request_stream_queue, state) do
      {{:value, request}, queue} = :queue.out(state.request_stream_queue)
      {ref, body, _from} = request
      window_size = get_window_size(state.conn, ref)
      dequeued_state = State.update_request_stream_queue(state, queue)

      cond do
        # Do nothing, wait for server (on stream/2) to give us more window size
        window_size == 0 ->
          {:noreply, state}

        IO.iodata_length(body) > window_size ->
          chunk_body_and_enqueue_rest(request, dequeued_state)

        true ->
          stream_body_and_reply(request, dequeued_state)
      end
    end

    @impl true
    def terminate(_reason, %{lane?: true}), do: :normal

    def terminate(reason, state) do
      Telemetry.execute(
        :stopped,
        %{streams_terminated: map_size(state.requests)},
        Map.put(state.telemetry_metadata, :reason, reason)
      )

      :normal
    end

    # A lane ends with its one request.
    defp lane_done({:noreply, %{lane?: true} = state} = reply),
      do: if(map_size(state.requests) == 0, do: {:stop, :normal, state}, else: reply)

    defp lane_done({:noreply, %{lane?: true} = state, _continue} = reply),
      do: if(map_size(state.requests) == 0, do: {:stop, :normal, state}, else: reply)

    # The connection of the channel has no call: a call that waits for a connection of
    # the channel takes it.
    defp lane_done({:noreply, state}), do: {:noreply, main_idle(state)}
    defp lane_done({:noreply, state, continue}), do: {:noreply, main_idle(state), continue}

    defp lane_done(reply), do: reply

    defp main_idle?(%{lane?: false, conn: %Mint.HTTP1{}} = state),
      do: map_size(state.requests) == 0

    defp main_idle?(_state), do: false

    defp main_idle(state) do
      if main_idle?(state),
        do: %{state | lanes: HTTP1Lanes.main_idle(state.lanes)},
        else: state
    end

    defp reconnect_for_request(state) do
      case connect(state.scheme, state.host, state.port, state.connect_opts) do
        {:ok, conn} ->
          generation = state.generation + 1

          Telemetry.execute(
            :connected,
            %{generation: generation},
            Map.put(state.telemetry_metadata, :reconnect, true)
          )

          {:ok, %{state | conn: conn, lazy_reconnect: false, generation: generation}}

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp schedule_keepalive(%{keepalive: interval} = state) when is_integer(interval) do
      Process.send_after(self(), :keepalive, interval)
      state
    end

    defp schedule_keepalive(state), do: state

    defp handle_keepalive(%{conn: %{state: :closed}} = state), do: {:noreply, state}

    defp handle_keepalive(%{conn: %Mint.HTTP1{}} = state), do: {:noreply, state}

    defp handle_keepalive(%{pings_unacked: unacked, keepalive_tolerance: tolerance} = state)
         when is_integer(tolerance) and unacked >= tolerance do
      Logger.warning(
        "Closing connection to #{state.scheme}://#{state.host}:#{state.port} after #{unacked} unacknowledged keepalive pings"
      )

      close_connection(state, :keepalive_timeout)
    end

    defp handle_keepalive(state) do
      case Mint.HTTP2.ping(state.conn) do
        {:ok, conn, _ref} ->
          {:noreply, %{State.update_conn(state, conn) | pings_unacked: state.pings_unacked + 1}}

        {:error, conn, reason} ->
          Logger.warning(
            "Closing connection to #{state.scheme}://#{state.host}:#{state.port} after failing to send keepalive ping: #{inspect(reason)}"
          )

          state
          |> State.update_conn(conn)
          |> close_connection(reason)
      end
    end

    defp close_connection(state, reason) do
      {:ok, conn} = Mint.HTTP.close(state.conn)

      state
      |> State.update_conn(conn)
      |> finish_all_pending_requests(reason)
    end

    defp acknowledge_pongs(state, responses) do
      pongs = Enum.count(responses, &match?({:pong, _ref}, &1))
      %{state | pings_unacked: state.pings_unacked - pongs}
    end

    # A Connect or gRPC-Web response is handed to its response process as it comes: it decides what the
    # status and the headers mean.
    defp route_response(response, state) do
      ref = elem(response, 1)

      if State.has_request_ref(state, ref) and State.raw_response?(state, ref) do
        process_connect_response(response, state)
      else
        process_response(response, state)
      end
    end

    defp process_connect_response({:status, request_ref, status}, state),
      do: consume_or_cancel_stream(state, request_ref, :status, status)

    defp process_connect_response({:headers, request_ref, headers}, state) do
      if State.empty_headers?(state, request_ref) do
        state
        |> State.update_response_headers(request_ref, headers)
        |> consume_or_cancel_stream(request_ref, :headers, headers)
      else
        consume_or_cancel_stream(state, request_ref, :trailers, headers)
      end
    end

    defp process_connect_response({:data, request_ref, data}, state),
      do: consume_or_cancel_stream(state, request_ref, :data, data)

    defp process_connect_response(response, state), do: process_response(response, state)

    # Frames may still arrive for a stream whose state was already dropped
    # (e.g. cancelled after its response process died mid-batch). Ignore them
    # instead of crashing the whole connection.
    defp process_response(response, state)
         when not State.has_request_ref(state, elem(response, 1)) do
      state
    end

    # An informational status fails the call, so the request ends here. A server could
    # otherwise repeat it, each one an error item that restarts the receive timeout.
    defp process_response({:status, request_ref, status}, state) when status < 200 do
      pid = State.stream_response_pid(state, request_ref)
      StreamResponseProcess.consume(pid, :error, status_error(status))
      StreamResponseProcess.done(pid)
      cancel_refused_stream(state, request_ref)
    end

    defp process_response({:status, request_ref, status}, state) do
      State.update_response_status(state, request_ref, status)
    end

    defp process_response({:headers, request_ref, headers}, state) do
      if State.empty_headers?(state, request_ref) do
        status = state.requests[request_ref].response.status

        case GRPC.Client.HTTPStatus.check(status, headers) do
          :ok ->
            content_type =
              headers |> GRPC.Transport.HTTP2.decode_headers() |> Map.get("content-type")

            if status != 200 or GRPC.Transport.HTTP2.grpc_content_type?(content_type) do
              new_state = State.update_response_headers(state, request_ref, headers)
              consume_or_cancel_stream(new_state, request_ref, :headers, headers)
            else
              error =
                GRPC.RPCError.exception(
                  GRPC.Status.unknown(),
                  "Unexpected content-type: #{inspect(content_type)}"
                )

              state
              |> consume_or_cancel_stream(request_ref, :error, error)
              |> cancel_refused_stream(request_ref)
            end

          {:error, error} ->
            end_stream_response(State.stream_response_pid(state, request_ref), error)
            cancel_refused_stream(state, request_ref)
        end
      else
        consume_or_cancel_stream(state, request_ref, :trailers, headers)
      end
    end

    defp process_response({:data, request_ref, new_data}, state) do
      consume_or_cancel_stream(state, request_ref, :data, new_data)
    end

    defp process_response({:error, request_ref, reason}, state) do
      state
      |> State.stream_response_pid(request_ref)
      |> end_stream_response(reason)

      drop_request(state, request_ref)
    end

    defp process_response({:done, request_ref}, state) do
      state
      |> State.stream_response_pid(request_ref)
      |> StreamResponseProcess.done()

      drop_request(state, request_ref)
    end

    defp status_error(status) do
      GRPC.RPCError.exception(GRPC.Status.internal(), "status got is #{status} instead of 200")
    end

    defp consume_or_cancel_stream(state, request_ref, type, data) do
      pid = State.stream_response_pid(state, request_ref)

      case StreamResponseProcess.consume(pid, type, data) do
        :ok -> state
        :cancel -> cancel_refused_stream(state, request_ref)
        {:error, reason} -> cancel_dead_stream(state, request_ref, pid, reason)
      end
    end

    # The response process refused the response and has queued the error. Reset the request so the
    # server stops sending, and ignore what is already in flight.
    defp cancel_refused_stream(state, request_ref) do
      state = drop_request(state, request_ref)

      reset_request(state, request_ref)
    end

    defp cancel_dead_stream(state, request_ref, pid, reason) do
      # A response process ends with its caller, which is how a caller that is done with a
      # stream releases it.
      level = if reason in [:normal, :shutdown], do: :debug, else: :warning

      Logger.log(
        level,
        "stream response process #{inspect(pid)} is not alive (#{inspect(reason)}), cancelling request #{inspect(request_ref)}"
      )

      :telemetry.execute(@stream_response_dead_event, %{}, %{
        request_ref: request_ref,
        stream_response_pid: pid,
        reason: reason
      })

      state = drop_request(state, request_ref)

      reset_request(state, request_ref)
    end

    # HTTP/2 resets the stream. HTTP/1 has no way to abandon one request, the
    # connection is closed instead.
    defp reset_request(%{conn: %Mint.HTTP2{}} = state, request_ref) do
      case Mint.HTTP2.cancel_request(state.conn, request_ref) do
        {:ok, conn} -> State.update_conn(state, conn)
        {:error, conn, _error} -> State.update_conn(state, conn)
      end
    end

    defp reset_request(state, _request_ref) do
      {:ok, conn} = Mint.HTTP.close(state.conn)
      State.update_conn(state, conn)
    end

    defp drop_request(state, request_ref) do
      {_ref, state} = State.pop_ref(state, request_ref)
      emit_streams(state)
      drop_queued_request_chunks(state, request_ref)
    end

    defp drop_queued_request_chunks(state, request_ref) do
      {dropped, kept} =
        state.request_stream_queue
        |> :queue.to_list()
        |> Enum.split_with(&match?({^request_ref, _body, _from}, &1))

      for {_ref, _body, from} <- dropped, not is_nil(from) do
        GenServer.reply(from, {:error, @request_cancelled_error})
      end

      State.update_request_stream_queue(state, :queue.from_list(kept))
    end

    defp chunk_body_and_enqueue_rest({request_ref, body, from}, state) do
      {head, tail} = chunk_body(body, get_window_size(state.conn, request_ref))

      case Mint.HTTP.stream_request_body(state.conn, request_ref, head) do
        {:ok, conn} ->
          queue = :queue.in_r({request_ref, tail, from}, state.request_stream_queue)

          new_state =
            state
            |> State.update_conn(conn)
            |> State.update_request_stream_queue(queue)

          {:noreply, new_state}

        {:error, conn, %Mint.HTTPError{reason: :closed_for_writing}} ->
          fail_unsendable_stream(state, conn, request_ref, from)

        {:error, conn, error} ->
          if from != nil do
            # We need an explicit reply here because the process that called this GenServer
            # isn't the same one that's expecting the reply.
            GenServer.reply(from, {:error, error})
          else
            state
            |> State.stream_response_pid(request_ref)
            |> StreamResponseProcess.consume(:error, error)
          end

          {:noreply, State.update_conn(state, conn), {:continue, :check_connection_status}}
      end
    end

    defp stream_body_and_reply({request_ref, body, from}, state) do
      send_eof? = is_nil(from)

      case stream_body(state.conn, request_ref, body, send_eof?) do
        {:ok, conn} ->
          if not send_eof? do
            GenServer.reply(from, :ok)
          end

          check_request_stream_queue(State.update_conn(state, conn))

        {:error, conn, %Mint.HTTPError{reason: :closed_for_writing}} ->
          fail_unsendable_stream(state, conn, request_ref, from)

        {:error, conn, error} ->
          if not send_eof? do
            GenServer.reply(from, {:error, error})
          else
            state
            |> State.stream_response_pid(request_ref)
            |> StreamResponseProcess.consume(:error, error)
          end

          {:noreply, State.update_conn(state, conn), {:continue, :check_connection_status}}
      end
    end

    # After GOAWAY, Mint takes no more request body for any stream, not even `:eof`,
    # and it sends no RST_STREAM. The server waits for the body, so the call and the
    # drain would not end. Drop the stream and fail it. The server sees the connection
    # close when the drain ends.
    defp fail_unsendable_stream(state, conn, request_ref, from) do
      state = state |> State.update_conn(conn) |> drop_unsendable_stream(request_ref)
      if from, do: GenServer.reply(from, {:error, @goaway_error})
      check_connection_status(state, nil)
    end

    defp drop_unsendable_stream(state, request_ref) do
      if State.has_request_ref(state, request_ref) do
        state
        |> State.stream_response_pid(request_ref)
        |> end_stream_response(@goaway_error)
      end

      state = drop_request(state, request_ref)

      reset_request(state, request_ref)
    end

    defp stream_body(conn, request_ref, body, true = _stream_eof?) do
      case Mint.HTTP.stream_request_body(conn, request_ref, body) do
        {:ok, conn} -> Mint.HTTP.stream_request_body(conn, request_ref, :eof)
        error -> error
      end
    end

    defp stream_body(conn, request_ref, body, false = _stream_eof?) do
      Mint.HTTP.stream_request_body(conn, request_ref, body)
    end

    def check_request_stream_queue(state) do
      if :queue.is_empty(state.request_stream_queue) do
        {:noreply, state}
      else
        {:noreply, state, {:continue, :process_request_stream_queue}}
      end
    end

    defp chunk_body(body, bytes_length) do
      case body do
        <<head::binary-size(^bytes_length), tail::binary>> -> {head, tail}
        _other -> {body, <<>>}
      end
    end

    def get_window_size(%Mint.HTTP2{} = conn, ref) do
      min(
        Mint.HTTP2.get_window_size(conn, {:request, ref}),
        Mint.HTTP2.get_window_size(conn, :connection)
      )
    end

    # HTTP/1 has no flow control.
    def get_window_size(_conn, _ref), do: 1_073_741_824

    defp finish_all_pending_requests(state, reason) do
      count = map_size(state.requests)
      metadata = Map.put(state.telemetry_metadata, :reason, reason)
      unless state.lane?, do: Telemetry.execute(:down, %{streams_terminated: count}, metadata)

      new_state =
        state.request_stream_queue
        |> :queue.to_list()
        |> Enum.reduce(state, fn {request_ref, _, _} = request, acc_state ->
          case request do
            {ref, _body, nil} ->
              acc_state
              |> State.stream_response_pid(ref)
              |> end_stream_response(@connection_closed_error)

            {ref, _body, from} ->
              acc_state
              |> State.stream_response_pid(ref)
              |> end_stream_response(@connection_closed_error)

              GenServer.reply(from, {:error, @connection_closed_error})
          end

          {_request_data, new_state} = State.pop_ref(acc_state, request_ref)
          new_state
        end)

      new_state.requests
      |> Enum.each(fn {ref, _} ->
        new_state
        |> State.stream_response_pid(ref)
        |> end_stream_response(@connection_closed_error)
      end)

      clean_state = State.update_request_stream_queue(%{new_state | requests: %{}}, :queue.new())

      if count > 0, do: emit_streams(clean_state)

      # A failed attempt already scheduled the next retry; ignore duplicate close events.
      if clean_state.retry_attempt > 0 do
        {:noreply, clean_state}
      else
        maybe_attempt_reconnect(clean_state)
      end
    end

    defp end_stream_response(pid, error) do
      StreamResponseProcess.consume(pid, :error, error)
      StreamResponseProcess.done(pid)
    end

    # A lane ends with its connection. Nobody is told: it is not the channel's connection.
    defp maybe_attempt_reconnect(%{lane?: true} = state), do: {:stop, :normal, state}

    # The pool already opened a replacement for a draining connection.
    defp maybe_attempt_reconnect(%{draining: true} = state) do
      send(state.parent, {:elixir_grpc, :connection_down, self()})
      {:stop, :normal, state}
    end

    defp maybe_attempt_reconnect(%{retry: 0} = state) do
      send(state.parent, {:elixir_grpc, :connection_down, self()})
      {:stop, :normal, state}
    end

    defp maybe_attempt_reconnect(%{retry_attempt: attempt} = state)
         when State.retries_exhausted?(state) do
      Logger.warning(
        "Connection retry exhausted (#{attempt}/#{state.retry}) for #{state.scheme}://#{state.host}:#{state.port}"
      )

      :telemetry.execute(
        @reconnect_exhausted_event,
        %{},
        reconnect_metadata(state, attempt)
      )

      send(state.parent, {:elixir_grpc, :connection_down, self()})
      {:stop, :normal, state}
    end

    defp maybe_attempt_reconnect(state) do
      # A GOAWAY leaves the socket open for reading, and nothing else closes it.
      {:ok, closed_conn} = Mint.HTTP.close(state.conn)
      state = State.update_conn(state, closed_conn)
      next_attempt = state.retry_attempt + 1

      Logger.info(
        "Attempting reconnection #{next_attempt}/#{state.retry} to #{state.scheme}://#{state.host}:#{state.port}"
      )

      start = System.monotonic_time()

      case connect(state.scheme, state.host, state.port, state.connect_opts) do
        {:ok, conn} ->
          Logger.info("Reconnected successfully to #{state.scheme}://#{state.host}:#{state.port}")

          :telemetry.execute(
            @reconnect_stop_event,
            %{duration: System.monotonic_time() - start},
            reconnect_metadata(state, next_attempt)
          )

          generation = state.generation + 1

          Telemetry.execute(
            :connected,
            %{generation: generation},
            Map.put(state.telemetry_metadata, :reconnect, true)
          )

          new_state = %{
            state
            | conn: conn,
              retry_attempt: 0,
              generation: generation,
              max_concurrent_streams: :unknown,
              settings_known?: false,
              pings_unacked: 0
          }

          {:noreply, observe_settings(new_state)}

        {:error, reason} ->
          Logger.warning(
            "Reconnection attempt #{next_attempt}/#{state.retry} failed: #{inspect(reason)}"
          )

          :telemetry.execute(
            @reconnect_error_event,
            %{duration: System.monotonic_time() - start},
            Map.put(reconnect_metadata(state, next_attempt), :reason, reason)
          )

          maybe_connect_error(state.telemetry_metadata, reason)
          timeout = state.retry_timeout_ms || retry_timeout(next_attempt)
          Process.send_after(self(), :reconnect, timeout)
          {:noreply, %{state | retry_attempt: next_attempt}}
      end
    end

    defp reconnect_metadata(state, attempt) do
      %{
        scheme: state.scheme,
        host: state.host,
        port: state.port,
        attempt: attempt,
        max: state.retry
      }
    end

    @doc false
    def retry_timeout(attempt) do
      timeout =
        if attempt < 11 do
          :math.pow(1.6, attempt - 1) * 1000
        else
          120_000
        end

      jitter = (:rand.uniform_real() - 0.5) / 2.5
      round(timeout + jitter * timeout)
    end

    # Also needed after a failed send. Mint 1.12 and later close the socket then, which
    # discards a `:tcp_closed` that was not read yet, so no message reports the closed
    # connection.
    defp check_connection_status(state, reason) do
      cond do
        Mint.HTTP.open?(state.conn) ->
          check_request_stream_queue(state)

        # An HTTP/1.1 connection closed with nothing in flight: because a call was
        # cancelled (HTTP/1.1 cannot abandon one request), or the server closed it while
        # idle. It opens again on the next call, and the channel stays up.
        match?(%Mint.HTTP1{}, state.conn) and not state.lane? and map_size(state.requests) == 0 ->
          {:noreply, %{state | lazy_reconnect: true}}

        # After a GOAWAY with NO_ERROR the server still answers the streams it accepted.
        # The last one to finish takes this to the clause below.
        is_nil(reason) and map_size(state.requests) > 0 and Mint.HTTP.open?(state.conn, :read) ->
          state |> notify_draining() |> check_request_stream_queue()

        true ->
          finish_all_pending_requests(state, reason || @connection_closed_error)
      end
    end

    # Tells the pool, once, to send new calls to another connection.
    defp notify_draining(%{notify_drain: true, draining: false} = state) do
      send(state.parent, {:elixir_grpc, :draining, self()})
      %{state | draining: true}
    end

    defp notify_draining(state), do: state

    defp observe_settings(%{conn: %Mint.HTTP2{}} = state) do
      max =
        normalize_max_streams(Mint.HTTP2.get_server_setting(state.conn, :max_concurrent_streams))

      if not state.settings_known? or max != state.max_concurrent_streams do
        Telemetry.execute(
          :settings,
          %{},
          Map.put(state.telemetry_metadata, :max_concurrent_streams, max)
        )
      end

      %{state | settings_known?: true, max_concurrent_streams: max}
    end

    defp observe_settings(state), do: %{state | settings_known?: true}

    defp emit_streams(%{lane?: true}), do: :ok

    defp emit_streams(state) do
      Telemetry.execute(:streams, %{active: map_size(state.requests)}, state.telemetry_metadata)
    end

    # Mint 1.x reports 100 both before an explicit peer value and when the peer
    # explicitly advertises 100. Treat it as unknown rather than inventing
    # finite capacity; an upstream SETTINGS-presence hook would remove this gap.
    defp normalize_max_streams(100), do: :unknown
    defp normalize_max_streams(:infinity), do: :infinity
    defp normalize_max_streams(value) when is_integer(value) and value > 0, do: value
    defp normalize_max_streams(_value), do: :unknown

    defp connect(scheme, host, port, opts) do
      timeout = get_in(opts, [:transport_opts, :timeout]) || @mint_default_connect_timeout
      deadline = connect_deadline(timeout)

      with {:ok, conn} <-
             Mint.HTTP.connect(
               scheme,
               host,
               port,
               Keyword.merge(opts,
                 mode: :passive,
                 protocols: Keyword.get(opts, :protocols, [:http2])
               )
             ),
           {:ok, conn} <- await_server_preface(conn, deadline) do
        Mint.HTTP.set_mode(conn, :active)
      end
    end

    defp await_server_preface(%Mint.HTTP2{state: :handshaking} = conn, deadline) do
      case Mint.HTTP.recv(conn, 0, remaining_time(deadline)) do
        {:ok, conn, []} ->
          await_server_preface(conn, deadline)

        {:error, _conn, reason, _responses} ->
          {:ok, _conn} = Mint.HTTP.close(conn)
          {:error, reason}
      end
    end

    defp await_server_preface(conn, _deadline) do
      if Mint.HTTP.open?(conn),
        do: {:ok, conn},
        else: {:error, %Mint.TransportError{reason: :closed}}
    end

    defp connect_deadline(:infinity), do: :infinity
    defp connect_deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

    defp remaining_time(:infinity), do: :infinity
    defp remaining_time(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

    defp connect_failed(metadata, reason) do
      maybe_connect_error(metadata, reason)
      Telemetry.execute(:stopped, %{streams_terminated: 0}, Map.put(metadata, :reason, reason))
    end

    defp maybe_connect_error(metadata, reason) do
      if stage = connect_stage(reason) do
        Telemetry.execute(
          :connect_error,
          %{},
          Map.merge(metadata, %{stage: stage, reason: reason})
        )
      end
    end

    defp connect_stage(%Mint.TransportError{reason: reason}), do: connect_stage(reason)
    defp connect_stage(%Mint.HTTPError{}), do: :http2
    defp connect_stage(reason) when reason in [:nxdomain, :host_not_found], do: :resolve

    defp connect_stage(reason) when reason in [:econnrefused, :enetunreach, :ehostunreach],
      do: :tcp

    defp connect_stage({:tls_alert, _detail}), do: :tls
    defp connect_stage({_tag, reason}), do: connect_stage(reason)
    defp connect_stage(_reason), do: nil
  end
end
