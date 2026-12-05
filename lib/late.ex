defmodule Late do
  @moduledoc ~S"""
  A WebSocket client built on Mint and `:gen_statem`.

  A connection module implements the `Late` behaviour and keeps its own
  callback state:

      defmodule MyConnection do
        @behaviour Late

        @impl true
        def init(_args), do: {:ok, %{messages: []}}

        @impl true
        def handle_connect(_headers, state) do
          {:reply, {:text, "hello"}, state}
        end

        @impl true
        def handle_call({:send, message}, from, state) do
          Late.reply(from, :ok)
          {:reply, {:text, message}, state}
        end

        @impl true
        def handle_in({:text, text}, state) do
          {:ok, %{state | messages: [text | state.messages]}}
        end
      end

      {:ok, pid} =
        Late.start_link(MyConnection, [], url: "ws://localhost:3000/websocket")

      :ok = Late.call(pid, {:send, "message"})

  Callback replies of the form `{:reply, frame_or_frames, state}` send
  WebSocket frames. Calls must be answered explicitly with `reply/2`.
  """
  @behaviour :gen_statem

  require Mint.HTTP
  require Logger

  @doc false
  defstruct [
    :opts,
    :conn,
    :websocket,
    :request_ref,
    :resp_headers,
    :state,
    close_received?: false,
    connect_attempts: 0
  ]

  ## Public API
  @type state :: term

  @type frame :: Mint.WebSocket.shorthand_frame() | Mint.WebSocket.frame()

  @type call_result ::
          {:ok, state}
          | {:reply, frame | [frame], state}
          | {:stop, state}
          | {:stop, reason :: term(), state}

  @type disconnect_reason ::
          {:close, code :: non_neg_integer() | nil, reason :: binary() | nil}
          | Mint.Types.error()
          | term()

  @doc """
  Initializes the connection module's callback state before connecting.
  """
  @callback init(term) :: {:ok, state}

  @doc """
  Invoked with the upgrade response headers after connecting or reconnecting.
  """
  @callback handle_connect(Mint.Types.headers(), state) :: call_result

  @doc """
  Invoked whenever the process is not connected and must decide what to do
  next: after the connection is lost, and after each failed attempt to connect.

  `connect_attempts` is the number of attempts to connect that have failed
  in a row since the last successful one. It is `0` right after the connection
  is lost, `1` after the first attempt with `connect: :async` fails or the
  first reconnect attempt fails, and so on.

  A server close frame is reported as `{:close, code, reason}`. A connection
  that fails or cannot be written to is reported with the Mint error, such as
  a `Mint.TransportError`. A frame from the server that cannot be decoded is
  reported with the decoding error. A failed attempt to connect is reported
  with its error, such as a `Mint.TransportError` or a
  `Mint.WebSocket.UpgradeFailureError` when the server rejects the upgrade.

  Return `{:reconnect, state}` to connect again after a delay; see
  "Reconnecting" in `start_link/3`. Return `{:stop, state}` to stop the
  process with an exit reason derived from `disconnect_reason`, or
  `{:stop, reason, state}` to stop it with `reason`.

  Not invoked when the process stops because a callback returned `{:stop, ...}`,
  or when the first attempt with `connect: :sync` fails, because
  `start_link/3` returns that error. When not implemented, the process stops.
  """
  @callback handle_disconnect(disconnect_reason, connect_attempts :: non_neg_integer(), state) ::
              {:reconnect, state} | {:stop, state} | {:stop, reason :: term(), state}

  @doc """
  Invoked when the server receives a call message sent by `Late.call/3`.

  You must reply to the calling process using `Late.reply/2`.
  Returning a `{:reply, [frame], state}` tuple will send the frames to the WebSocket server,
  not the calling process.
  """
  @callback handle_call(term, {pid, term}, state) :: call_result

  @doc """
  Invoked when the server receives a WebSocket frame.
  """
  @callback handle_in(frame, state) :: call_result

  @doc """
  Invoked when the server receives any message that is not a call or WebSocket frame.
  """
  @callback handle_info(any(), state) :: call_result
  @optional_callbacks handle_call: 3,
                      handle_disconnect: 3,
                      handle_info: 2,
                      handle_connect: 2,
                      handle_in: 2

  @doc """
  Replies to the given `Late.call/3` caller.

  Wrapper for `:gen_statem.reply/2`.
  """
  def reply(from, reply) do
    :gen_statem.reply(from, reply)
  end

  @doc """
  Calls the given server.

  Wrapper for `:gen_statem.call/3`.
  """
  def call(server, message, timeout \\ 5000) do
    :gen_statem.call(server, message, timeout)
  end

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, opts}}
  end

  @doc """
  Starts a linked WebSocket connection using `module` as its callback module.

  The callback module is initialized with `args` before the connection is
  opened.

  ## Options

    * `:url` - required WebSocket URL using the `ws` or `wss` scheme
    * `:headers` - request headers sent during the WebSocket upgrade
    * `:connect` - `:sync` or `:async`; defaults to `:sync`. See
      "Connecting" below
    * `:connect_timeout` - timeout in milliseconds for connecting and receiving
      the upgrade response; defaults to `1000`
    * `:reconnect_backoff` - delays between reconnect attempts, as `[min: ms, max: ms]`;
      defaults to `[min: 1000, max: 30_000]`. See "Reconnecting" below
    * `:mint_opts` - options passed to `Mint.HTTP1.connect/4`
    * `:websocket_opts` - options passed to `Mint.WebSocket.upgrade/5`
    * `:name` - a local atom, `{:global, term}`, or `{:via, module, term}` name
    * `:hibernate_after`, `:debug`, and `:spawn_opt` - options passed to
      `:gen_statem.start_link/4`

  ## Connecting

  With `connect: :sync`, the connection is established before `start_link/3`
  returns. If connecting fails, `start_link/3` returns `{:error, reason}` and
  no process is left running.

  With `connect: :async`, `start_link/3` returns `{:ok, pid}` as soon as the
  callback module is initialized, and the process connects afterwards. The
  first attempt runs before any calls or messages are handled. If it fails,
  `c:handle_disconnect/3` is invoked with `connect_attempts` set to `1`, and
  decides whether to try again; see "Reconnecting". Use this when the process
  is started by a supervisor and a WebSocket server that is unreachable should
  not block or fail the supervisor's startup.

  ## Reconnecting

  When `c:handle_disconnect/3` returns `{:reconnect, state}`, the process
  waits and then connects again. Each failed attempt invokes
  `c:handle_disconnect/3` again. After connecting, `c:handle_connect/2` is
  invoked again.

  While waiting, `c:handle_call/3` and `c:handle_info/2` are still invoked.
  Frames they return in `{:reply, frames, state}` cannot be sent, so they are
  dropped and a warning is logged. Keep track of whether the connection is up
  in `c:handle_connect/2` and `c:handle_disconnect/3` to buffer or reject
  messages yourself.
  """
  def start_link(module, args, opts) do
    opts = Late.Options.validate!(opts)
    {gen_statem_opts, opts} = Keyword.split(opts, [:hibernate_after, :debug, :spawn_opt])
    start_args = {module, args, opts}

    case Keyword.get(opts, :name) do
      nil ->
        :gen_statem.start_link(__MODULE__, start_args, gen_statem_opts)

      atom when is_atom(atom) ->
        :gen_statem.start_link({:local, atom}, __MODULE__, start_args, gen_statem_opts)

      {:global, _term} = tuple ->
        :gen_statem.start_link(tuple, __MODULE__, start_args, gen_statem_opts)

      {:via, _via_module, _term} = tuple ->
        :gen_statem.start_link(tuple, __MODULE__, start_args, gen_statem_opts)
    end
  end

  ## Callbacks

  @impl :gen_statem
  def callback_mode, do: :state_functions

  @doc false
  @impl :gen_statem
  def terminate(_reason, _state_name, %__MODULE__{conn: nil}), do: :ok

  def terminate(_reason, _state_name, %__MODULE__{} = state) do
    _ = close_connection(state, :close)
    :ok
  end

  ## Init callbacks

  @doc false
  @impl :gen_statem
  def init({mod, args, opts}) do
    case mod.init(args) do
      {:ok, mod_state} ->
        state = %__MODULE__{opts: opts, state: {mod, mod_state}}

        case Keyword.get(opts, :connect, :sync) do
          :sync ->
            case connect(state) do
              {:ok, state, actions} -> {:ok, :connected, state, actions}
              {:error, reason} -> {:error, reason}
            end

          :async ->
            # The internal event runs before any message in the mailbox, so
            # calls and messages sent during the first attempt wait until it
            # has finished.
            {:ok, :disconnected, state, {:next_event, :internal, :connect}}
        end
    end
  end

  # Opens the connection and performs the WebSocket upgrade. Returns the
  # actions to run once the process is in the `connected` state.
  defp connect(%__MODULE__{opts: opts} = state) do
    connect_timeout = Keyword.get(opts, :connect_timeout, 1000)

    mint_opts = Keyword.get(opts, :mint_opts, [])
    mint_opts = Keyword.put(mint_opts, :mode, :passive)

    mint_opts =
      Keyword.update(
        mint_opts,
        :transport_opts,
        [timeout: connect_timeout],
        fn transport_opts ->
          Keyword.put_new(transport_opts, :timeout, connect_timeout)
        end
      )

    mint_websocket_opts = Keyword.get(opts, :websocket_opts, [])
    uri = URI.parse(Keyword.fetch!(opts, :url))
    headers = Keyword.get(opts, :headers, [])

    {http_scheme, ws_scheme} =
      case uri.scheme do
        "ws" -> {:http, :ws}
        "wss" -> {:https, :wss}
      end

    uri =
      case uri.path do
        nil -> Map.put(uri, :path, "/")
        _ -> uri
      end

    path =
      case uri.query do
        nil -> uri.path
        query -> uri.path <> "?" <> query
      end

    # `connect_timeout` is a budget for the whole handshake, so the deadline
    # starts before connecting rather than being restarted per step.
    deadline = System.monotonic_time(:millisecond) + connect_timeout

    # TODO Make HTTP1 configurable
    with {:ok, conn} <- Mint.HTTP1.connect(http_scheme, uri.host, uri.port, mint_opts),
         {:ok, conn, ref} <-
           Mint.WebSocket.upgrade(ws_scheme, conn, path, headers, mint_websocket_opts),
         {:ok, conn, status, resp_headers, rest} <-
           recv_upgrade_response(conn, ref, deadline),
         {:ok, conn} <- Mint.HTTP.set_mode(conn, :active),
         {:ok, conn, websocket} <- Mint.WebSocket.new(conn, ref, status, resp_headers),
         # In some cases the data from recv might already contain
         # the initial frames, so we decode those.
         # To similate this happening, add a delay after Mint.WebSocket.upgrade
         {:ok, websocket, initial_data} <- maybe_decode_initial_data(conn, websocket, rest) do
      initial_frames =
        Enum.map(initial_data, &{:next_event, :internal, {:handle_frame, &1}})

      state = %{
        state
        | conn: conn,
          websocket: websocket,
          resp_headers: resp_headers,
          request_ref: ref,
          close_received?: close_frame?(initial_data),
          connect_attempts: 0
      }

      {:ok, state, [{:next_event, :internal, :maybe_handle_connect}] ++ initial_frames}
    else
      {:error, reason} ->
        {:error, reason}

      {:error, conn, reason, _response} ->
        # Mint.HTTP.recv error
        Mint.HTTP.close(conn)
        {:error, reason}

      {:error, conn, reason} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end

  # The upgrade response can be split over several TCP packets, so keep
  # receiving until Mint has parsed both the status and the headers. Mint emits
  # the 101's `:headers` and `:done` in the same pass, so once those are in
  # hand the remaining responses are the complete rest of the response.
  defp recv_upgrade_response(conn, ref, deadline) do
    recv_until_response(conn, ref, deadline, [])
  end

  # Informational responses precede the final upgrade response and do not
  # complete the request. A 101 is the upgrade itself, so keep that one.
  defp recv_until_response(conn, ref, deadline, [
         {:status, ref, status},
         {:headers, ref, _headers} | rest
       ])
       when status in 100..199 and status != 101 do
    recv_until_response(conn, ref, deadline, rest)
  end

  defp recv_until_response(conn, ref, _deadline, [
         {:status, ref, status},
         {:headers, ref, resp_headers} | rest
       ]) do
    {:ok, conn, status, resp_headers, rest}
  end

  defp recv_until_response(conn, ref, deadline, responses) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    with {:ok, conn, more} <- Mint.HTTP.recv(conn, 0, timeout) do
      # Optional status reasons are metadata, not part of the upgrade payload.
      more = Enum.reject(more, &match?({:status_reason, ^ref, _reason}, &1))
      recv_until_response(conn, ref, deadline, responses ++ more)
    end
  end

  defp maybe_decode_initial_data(_conn, websocket, [{:done, _ref}]), do: {:ok, websocket, []}

  defp maybe_decode_initial_data(conn, websocket, [{:data, ref, data}, {:done, ref}]) do
    case Mint.WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} -> {:ok, websocket, frames}
      # Return the connection so that `connect/1` can close it.
      {:error, _websocket, reason} -> {:error, conn, reason}
    end
  end

  ## State functions
  @doc false
  def disconnected(event_type, :connect, state)
      when event_type in [:internal, :state_timeout] do
    case connect(state) do
      {:ok, state, actions} ->
        {:next_state, :connected, state, actions}

      {:error, reason} ->
        state = %{state | connect_attempts: state.connect_attempts + 1}
        maybe_reconnect(reason, state)
    end
  end

  # Frames from the lost connection that were still queued when it was lost.
  def disconnected(:internal, {:handle_frame, _frame}, _state) do
    :keep_state_and_data
  end

  def disconnected({:call, from}, msg, %{state: {mod, mod_state}} = state) do
    handle(mod, :handle_call, [msg, from, mod_state], from, state)
  end

  def disconnected(:info, msg, %{state: {mod, mod_state}} = state) do
    maybe_handle(mod, :handle_info, [msg, mod_state], state)
  end

  @doc false
  def connected(:info, message, state)
      when Mint.HTTP.is_connection_message(state.conn, message) do
    ref = state.request_ref

    with {:ok, conn, [{:data, ^ref, data}]} <- Mint.WebSocket.stream(state.conn, message),
         {:ok, websocket, frames} <- Mint.WebSocket.decode(state.websocket, data) do
      # Send each frame as a new action
      actions = Enum.map(frames, &{:next_event, :internal, {:handle_frame, &1}})

      close_received? = state.close_received? or close_frame?(frames)
      state = %{state | conn: conn, websocket: websocket, close_received?: close_received?}
      {:keep_state, state, actions}
    else
      # Data that cannot be decoded at all fails the connection, like a frame
      # that cannot be decoded.
      {:error, websocket, reason} ->
        state = %{state | websocket: websocket}
        disconnect(reason, state, {:close, decode_error_close_code(reason), ""})

      # Handle stream errors
      {:error, conn, reason, _responses} ->
        disconnect(reason, %{state | conn: conn})

      :unknown ->
        :keep_state_and_data
    end
  end

  def connected(:info, msg, %{state: {mod, mod_state}} = state) do
    maybe_handle(mod, :handle_info, [msg, mod_state], state)
  end

  def connected(:internal, :maybe_handle_connect, %{state: {mod, mod_state}} = state) do
    maybe_handle(mod, :handle_connect, [state.resp_headers, mod_state], state)
  end

  def connected(:internal, {:handle_frame, {:ping, data}}, state) do
    state
    |> send_frame({:pong, data})
    |> after_send()
  end

  def connected(:internal, {:handle_frame, {:pong, _data}}, state) do
    {:keep_state, state}
  end

  def connected(:internal, {:handle_frame, {op, text}}, state) when op in [:text, :binary] do
    {mod, mod_state} = state.state
    maybe_handle(mod, :handle_in, [{op, text}, mod_state], state)
  end

  def connected(:internal, {:handle_frame, {:close, code, reason}}, state) do
    disconnect({:close, code, reason}, state)
  end

  # Mint.WebSocket returns a frame it cannot decode as `{:error, reason}` among
  # the other frames. RFC 6455 requires the client to fail the connection.
  def connected(:internal, {:handle_frame, {:error, reason}}, state) do
    disconnect(reason, state, {:close, decode_error_close_code(reason), ""})
  end

  def connected(:internal, {:handle_frame, frame}, _state) do
    Logger.error("Received unknown websocket frame #{inspect(frame)}")
    :keep_state_and_data
  end

  def connected({:call, from}, msg, %{state: {mod, mod_state}} = state) do
    # In Postgrex there is a hack here:
    # https://github.com/elixir-ecto/postgrex/blob/cb6bdbcbbb03edd78bd396f922f23abcd77bb393/lib/postgrex/simple_connection.ex#L370-L377
    # I could not replicate what it solved and it should no longer be needed in OTP 26:
    # https://github.com/erlang/otp/pull/7081
    handle(mod, :handle_call, [msg, from, mod_state], from, state)
  end

  defp send_frame(state, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(state.websocket, frame),
         state = put_in(state.websocket, websocket),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.request_ref, data) do
      {:ok, put_in(state.conn, conn)}
    else
      {:error, %Mint.WebSocket{} = websocket, reason} ->
        # Frame cannot be encoded
        {:error, put_in(state.websocket, websocket), reason}

      {:error, conn, reason} ->
        # Frame cannot be written
        {:disconnected, put_in(state.conn, conn), reason}
    end
  end

  defp send_frames(%{conn: nil} = state, _frames) do
    Logger.warning("Dropping frames returned by a callback while disconnected")
    {:ok, state}
  end

  defp send_frames(state, frames) do
    Enum.reduce_while(frames, {:ok, state}, fn frame, {:ok, state} ->
      case send_frame(state, frame) do
        {:ok, state} -> {:cont, {:ok, state}}
        error -> {:halt, error}
      end
    end)
  end

  defp close_frame?(frames), do: Enum.any?(frames, &match?({:close, _code, _reason}, &1))

  defp after_send({:ok, state}), do: {:keep_state, state}
  defp after_send({:error, state, reason}), do: {:stop, reason, state}

  # A server may shut down its side of the socket right after sending a close
  # frame. The server would discard new replies.
  defp after_send({:disconnected, %{close_received?: true} = state, _reason}),
    do: {:keep_state, state}

  defp after_send({:disconnected, state, reason}), do: disconnect(reason, state)

  defp disconnect(reason, state) do
    close_frame =
      case reason do
        {:close, code, close_reason} -> {:close, code, close_reason}
        _other -> :close
      end

    disconnect(reason, state, close_frame)
  end

  defp disconnect(reason, state, close_frame) do
    state = %{close_connection(state, close_frame) | conn: nil}
    maybe_reconnect(reason, state)
  end

  # Lets the callback module decide whether to connect again. The process
  # stops when the callback returns `{:stop, state}` or is not implemented.
  defp maybe_reconnect(reason, %{state: {mod, mod_state}} = state) do
    result =
      if function_exported?(mod, :handle_disconnect, 3) do
        mod.handle_disconnect(reason, state.connect_attempts, mod_state)
      else
        {:stop, mod_state}
      end

    case result do
      {:stop, mod_state} ->
        {:stop, stop_reason(reason), %{state | state: {mod, mod_state}}}

      {:stop, stop_reason, mod_state} ->
        {:stop, stop_reason, %{state | state: {mod, mod_state}}}

      {:reconnect, mod_state} ->
        state = %{state | state: {mod, mod_state}}
        {:next_state, :disconnected, state, reconnect_timeout(state)}
    end
  end

  # Exponential backoff with jitter. The delay is between half of the current
  # step and the full step, where the step doubles with each failed attempt.
  defp reconnect_timeout(%{opts: opts, connect_attempts: connect_attempts}) do
    reconnect_backoff = Keyword.get(opts, :reconnect_backoff, [])
    backoff_min = Keyword.get(reconnect_backoff, :min, 1_000)
    backoff_max = Keyword.get(reconnect_backoff, :max, 30_000)

    step = min(backoff_max, backoff_min * Integer.pow(2, min(connect_attempts, 16)))
    half = div(step, 2)
    {:state_timeout, half + :rand.uniform(step - half + 1) - 1, :connect}
  end

  # 1007 is for data that does not match the frame type, 1002 for any other
  # protocol error.
  defp decode_error_close_code({:invalid_utf8, _data}), do: 1007
  defp decode_error_close_code(_reason), do: 1002

  defp stop_reason({:close, 1000, _reason}), do: :normal
  defp stop_reason({:close, code, reason}), do: {:shutdown, {code, reason}}
  defp stop_reason(reason), do: reason

  # Sends `close_frame` if the socket is still open, then closes it. Errors are
  # ignored because the connection is being discarded either way.
  defp close_connection(state, close_frame) do
    state =
      if Mint.HTTP.open?(state.conn) do
        case send_frame(state, close_frame) do
          {:ok, state} -> state
          {_error, state, _reason} -> state
        end
      else
        state
      end

    {:ok, conn} = Mint.HTTP.close(state.conn)
    flush_socket_messages(Mint.HTTP.get_socket(conn))
    %{state | conn: conn}
  end

  # A closed socket sends no more messages, but some may already be in the
  # mailbox. Without this, they would reach `handle_info/2` after reconnecting.
  defp flush_socket_messages(socket) do
    receive do
      {tag, ^socket, _data} when tag in [:tcp, :ssl, :tcp_error, :ssl_error] ->
        flush_socket_messages(socket)

      {tag, ^socket} when tag in [:tcp_closed, :ssl_closed] ->
        flush_socket_messages(socket)
    after
      0 -> :ok
    end
  end

  ## Helpers

  defp maybe_handle(mod, fun, args, state) do
    if function_exported?(mod, fun, length(args)) do
      handle(mod, fun, args, nil, state)
    else
      :keep_state_and_data
    end
  end

  defp handle(mod, fun, args, _from, state) do
    case apply(mod, fun, args) do
      {:ok, mod_state} ->
        {:keep_state, %{state | state: {mod, mod_state}}}

      {:reply, reply, mod_state} ->
        state = %{state | state: {mod, mod_state}}

        state
        |> send_frames(List.wrap(reply))
        |> after_send()

      {:stop, mod_state} ->
        {:stop, :normal, %{state | state: {mod, mod_state}}}

      {:stop, reason, mod_state} ->
        {:stop, reason, %{state | state: {mod, mod_state}}}
    end
  end
end
