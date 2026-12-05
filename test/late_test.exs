defmodule LateTest do
  use ExUnit.Case
  import ExUnit.CaptureLog

  doctest Late

  defmodule TestConnection do
    @behaviour Late

    def server_disconnect(pid, type) do
      Process.send(pid, {:disconnect, type}, [])
    end

    @impl true
    def init(init) do
      {:ok, Enum.into(init, %{})}
    end

    @impl true
    def handle_connect(_headers, state) do
      {:reply, {:text, "hi"}, state}
    end

    @impl true
    def handle_disconnect(reason, _connect_attempts, state) do
      Process.send(state.test_pid, {:handle_disconnect, reason}, [])

      case state do
        %{stop_reason: stop_reason} -> {:stop, stop_reason, state}
        _state -> {:stop, state}
      end
    end

    @impl true
    def handle_call({:test_call, msg}, from, state) do
      Late.reply(from, :ok)
      {:reply, {:text, msg}, state}
    end

    def handle_call(:kill_server_worker, from, state) do
      {:reply, {:text, "kill"}, state |> Map.put(:from, from)}
    end

    def handle_call(:disconnect, from, state) do
      Late.reply(from, :ok)
      {:stop, state}
    end

    @impl true
    def handle_in({:text, "Greetings!"} = msg, state) do
      Process.send(state.test_pid, {:handle_in, msg}, [])
      {:ok, state}
    end

    def handle_in({:text, "bye" <> _text}, state) do
      {:stop, state}
    end

    def handle_in({:text, "reply after delay"}, state) do
      Process.sleep(50)
      {:reply, {:text, "late reply"}, state}
    end

    @impl true
    def handle_info({:disconnect, :normal_close}, state),
      do: {:reply, {:text, "normal_close"}, state}

    def handle_info({:disconnect, :error_close}, state),
      do: {:reply, {:text, "error_close"}, state}

    def handle_info(message, state) do
      {:reply, [{:text, "message one"}, {:text, message}], state}
    end
  end

  defmodule ReconnectingConnection do
    @behaviour Late

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_connect(_headers, test_pid) do
      send(test_pid, {:connected, self()})
      {:ok, test_pid}
    end

    @impl true
    def handle_disconnect(reason, connect_attempts, test_pid) do
      send(test_pid, {:handle_disconnect, reason, connect_attempts})
      {:reconnect, test_pid}
    end

    @impl true
    def handle_call({:send, text}, from, test_pid) do
      Late.reply(from, :ok)
      {:reply, {:text, text}, test_pid}
    end

    @impl true
    def handle_info(message, test_pid) do
      send(test_pid, {:handle_info, message})
      {:ok, test_pid}
    end
  end

  # Gives up once `max_connect_attempts` attempts to connect have failed.
  defmodule GiveUpConnection do
    @behaviour Late

    @impl true
    def init({test_pid, max_connect_attempts}), do: {:ok, {test_pid, max_connect_attempts}}

    @impl true
    def handle_disconnect(reason, connect_attempts, {test_pid, max_connect_attempts} = state) do
      send(test_pid, {:handle_disconnect, reason, connect_attempts})

      if connect_attempts < max_connect_attempts,
        do: {:reconnect, state},
        else: {:stop, state}
    end
  end

  defmodule ConnectOnlyConnection do
    @behaviour Late

    @impl true
    def init(state), do: {:ok, state}
  end

  defmodule TestHeadersConnection do
    @behaviour Late

    @impl true
    def init(init) do
      {:ok, Enum.into(init, %{})}
    end

    @impl true
    def handle_connect(headers, state) do
      Process.send(state.test_pid, {:headers, headers}, [])
      {:stop, state}
    end
  end

  test "connects to a server and send and receive a message" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    {:ok, _} =
      Late.start_link(
        TestConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    assert_receive {:handle_in, {:text, "Greetings!"}}
    assert_receive {:server_msg, {:text, "hi"}}
  end

  test "can receive messages" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    {:ok, _} =
      Late.start_link(
        TestConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    assert_receive {:server_msg, {:text, "hi"}}
  end

  test "can disconnect" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    {:ok, pid} =
      Late.start_link(
        TestConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    assert_receive {:server_msg, {:text, "hi"}}
    Late.call(pid, :disconnect)
    Process.sleep(20)
    refute Process.alive?(pid)
  end

  test "sends a close frame when the connection process terminates" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    {:ok, pid} =
      Late.start_link(
        TestConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    assert_receive {:server_msg, {:text, "hi"}}
    :ok = :gen_statem.stop(pid)
    assert_receive {:server_terminate, :remote}
  end

  test "can read headers" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    {:ok, _pid} =
      Late.start_link(
        TestHeadersConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    assert_receive {:headers, headers}
    headers = Enum.into(headers, %{})
    assert headers["x-test-header"] == "123"
  end

  test "handles normal server-side disconnects by exiting normally" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    {:ok, pid} =
      Late.start_link(
        TestConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    TestConnection.server_disconnect(pid, :normal_close)
    assert_receive {:handle_disconnect, {:close, 1000, "Bye!"}}
    Process.sleep(20)
    refute Process.alive?(pid)
  end

  test "handles abnormal server-side disconnects by exiting with error" do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    url =
      URI.parse("ws://localhost:8888/websocket")
      |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

    Process.flag(:trap_exit, true)

    {:ok, pid} =
      Late.start_link(
        TestConnection,
        [test_pid: self()],
        url: URI.to_string(url)
      )

    TestConnection.server_disconnect(pid, :error_close)
    assert_receive {:handle_disconnect, {:close, 1011, "Oops"}}
    assert_receive {:EXIT, ^pid, {:shutdown, {1011, "Oops"}}}
    refute Process.alive?(pid)
  end

  test "exits with the reason handle_disconnect returns in {:stop, reason, state}" do
    Process.flag(:trap_exit, true)

    capture_log(fn ->
      {:ok, pid} =
        Late.start_link(
          TestConnection,
          [test_pid: self(), stop_reason: :custom],
          url: test_url()
        )

      TestConnection.server_disconnect(pid, :error_close)
      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}}
      assert_receive {:EXIT, ^pid, :custom}
    end)
  end

  describe "option validation" do
    test "requires a URL" do
      assert_raise NimbleOptions.ValidationError, ~r/required :url option not found/, fn ->
        Late.start_link(ConnectOnlyConnection, [], [])
      end
    end

    test "requires a WebSocket URL" do
      assert_raise NimbleOptions.ValidationError, ~r/URL scheme to be ws or wss/, fn ->
        Late.start_link(ConnectOnlyConnection, [], url: "https://example.com/websocket")
      end
    end

    test "requires a URL host" do
      assert_raise NimbleOptions.ValidationError, ~r/URL to include a host/, fn ->
        Late.start_link(ConnectOnlyConnection, [], url: "ws:/websocket")
      end
    end

    test "rejects invalid option values" do
      assert_raise NimbleOptions.ValidationError, fn ->
        Late.start_link(ConnectOnlyConnection, [],
          url: "ws://localhost/websocket",
          connect_timeout: -1
        )
      end
    end

    test "rejects unknown options" do
      assert_raise NimbleOptions.ValidationError, ~r/unknown options/, fn ->
        Late.start_link(ConnectOnlyConnection, [],
          url: "ws://localhost/websocket",
          unknown: true
        )
      end
    end
  end

  describe "connection failures" do
    test "does not start when attempting to connect" do
      {:error, %Mint.TransportError{reason: :econnrefused}} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: "ws://localhost:25"
        )
    end

    test "does not start when connecting to host that offers no websocket" do
      {:error, %Mint.WebSocket.UpgradeFailureError{}} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: "ws://localhost:8888/text"
        )
    end

    test "does not start when connection times out" do
      {:error, %Mint.TransportError{reason: :timeout}} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: "ws://localhost:8888/sleep",
          connect_timeout: 100
        )
    end

    test "waits for the upgrade after informational responses" do
      for mint_opts <- [[], [optional_responses: [:status_reason]]] do
        {server, port} =
          start_split_upgrade_server(
            "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n"
          )

        on_exit(fn -> send(server, :stop) end)

        assert {:ok, pid} =
                 Late.start_link(ConnectOnlyConnection, [],
                   url: "ws://localhost:#{port}/websocket",
                   mint_opts: mint_opts
                 )

        :ok = :gen_statem.stop(pid)
      end
    end

    test "connects when Mint includes the optional status reason" do
      {server, port} = start_split_upgrade_server()
      on_exit(fn -> send(server, :stop) end)

      assert {:ok, pid} =
               Late.start_link(ConnectOnlyConnection, [],
                 url: "ws://localhost:#{port}/websocket",
                 mint_opts: [optional_responses: [:status_reason]]
               )

      :ok = :gen_statem.stop(pid)
    end

    test "connects when the upgrade response is split across TCP messages" do
      {server, port} = start_split_upgrade_server()
      on_exit(fn -> send(server, :stop) end)

      assert {:ok, pid} =
               Late.start_link(
                 ConnectOnlyConnection,
                 [],
                 url: "ws://localhost:#{port}/websocket"
               )

      :ok = :gen_statem.stop(pid)
    end

    test "exits when the connection is closed" do
      client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

      url =
        URI.parse("ws://localhost:8888/websocket")
        |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))

      {:ok, pid} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: URI.to_string(url)
        )

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {%Mint.TransportError{reason: :closed}, _} =
          catch_exit(Late.call(pid, :kill_server_worker))
      end)
    end

    test "exits with the send error when a callback cannot send its reply" do
      client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

      url =
        URI.parse("ws://localhost:8888/websocket")
        |> URI.append_query(URI.encode_query(%{test_pid: client_pid, send_ping: false}))

      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} =
          Late.start_link(
            TestConnection,
            [test_pid: self()],
            url: URI.to_string(url)
          )

        assert_receive {:server_msg, {:text, "hi"}}

        state = get_connection_state(pid)
        {:ok, closed_conn} = Mint.HTTP.close(state.conn)

        replace_connection_state(pid, fn state ->
          %{state | conn: closed_conn}
        end)

        send(pid, :trigger_send)

        assert_receive {:handle_disconnect, %Mint.TransportError{reason: :closed}}
        assert_receive {:EXIT, ^pid, %Mint.TransportError{reason: :closed}}
      end)
    end

    test "calls handle_disconnect and exits on a transport error" do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} =
          Late.start_link(
            TestConnection,
            [test_pid: self()],
            url: test_url()
          )

        assert_receive {:server_msg, {:text, "hi"}}

        state = get_connection_state(pid)
        send(pid, {:tcp_error, state.conn.socket, :econnreset})

        assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnreset}}
        assert_receive {:EXIT, ^pid, %Mint.TransportError{reason: :econnreset}}
        assert_receive {:server_terminate, _reason}
      end)
    end
  end

  describe "server close" do
    # The server sends a frame the client replies to, then a close frame, and
    # then shuts down its side of the socket. A client's reply can't be written;
    # the close frame should still be reported.
    test "reports the close frame when replying to an earlier frame fails" do
      text = "reply after delay"
      frames = [<<0x81, byte_size(text)>>, text, <<0x88, 6, 1011::16, "Oops">>]
      port = start_raw_websocket_server(frames)

      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: "ws://localhost:#{port}/websocket"
        )

      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}}
      assert_receive {:EXIT, ^pid, {:shutdown, {1011, "Oops"}}}
    end
  end

  describe "invalid frames" do
    @describetag capture_log: true

    # The client sends "hi" when connected, after which the server sends the
    # frames.
    defp start_with_frames(frames, opts \\ []) do
      port = start_raw_websocket_server(frames, [half_close: false] ++ opts)

      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: "ws://localhost:#{port}/websocket"
        )

      pid
    end

    test "fails the connection on a frame with a reserved opcode" do
      pid = start_with_frames([<<0x83, 3>>, "bad"])

      assert_receive {:handle_disconnect, {:unsupported_opcode, <<3::4>>}}
      assert_receive {:EXIT, ^pid, {:unsupported_opcode, <<3::4>>}}

      assert_receive {:raw_websocket_server_received, data}
      assert client_close_code(data) == 1002
    end

    test "fails the connection on a text frame with invalid UTF-8" do
      pid = start_with_frames([<<0x81, 2, 0xC3, 0x28>>])

      assert_receive {:handle_disconnect, {:invalid_utf8, <<0xC3, 0x28>>}}
      assert_receive {:EXIT, ^pid, {:invalid_utf8, <<0xC3, 0x28>>}}

      assert_receive {:raw_websocket_server_received, data}
      assert client_close_code(data) == 1007
    end

    # The client's "hi" can reach the server before the close frame, so this
    # test does not check the close code.
    test "fails the connection on an invalid frame sent with the upgrade response" do
      pid = start_with_frames([<<0x83, 3>>, "bad"], with_upgrade: true)

      assert_receive {:handle_disconnect, {:unsupported_opcode, <<3::4>>}}
      assert_receive {:EXIT, ^pid, {:unsupported_opcode, <<3::4>>}}
    end
  end

  describe "reconnecting" do
    test "reconnects when handle_disconnect returns :reconnect" do
      {:ok, pid} =
        Late.start_link(ReconnectingConnection, self(),
          url: test_url(),
          reconnect_backoff: [min: 0, max: 0]
        )

      assert_receive {:connected, ^pid}
      :ok = Late.call(pid, {:send, "error_close"})

      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}, 0}
      assert_receive {:connected, ^pid}

      :ok = Late.call(pid, {:send, "after reconnect"})
      assert_receive {:server_msg, {:text, "after reconnect"}}
    end

    test "invokes callbacks while waiting and drops the frames they return" do
      {:ok, pid} =
        Late.start_link(ReconnectingConnection, self(),
          url: test_url(),
          reconnect_backoff: [min: 60_000, max: 60_000]
        )

      assert_receive {:connected, ^pid}
      :ok = Late.call(pid, {:send, "error_close"})
      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}, 0}

      log =
        capture_log(fn ->
          assert :ok = Late.call(pid, {:send, "while disconnected"})
          # The callback replies before the frames are dropped, so wait until
          # the process has finished handling the call.
          assert {:disconnected, _state} = :sys.get_state(pid)
        end)

      assert log =~ "Dropping frames returned by a callback while disconnected"

      send(pid, :hello)
      assert_receive {:handle_info, :hello}
      refute_received {:server_msg, {:text, "while disconnected"}}
    end

    test "drops frames that arrived after the close frame" do
      frames = [<<0x88, 6, 1011::16, "Oops">>, <<0x81, 5>>, "later"]
      port = start_raw_websocket_server(frames)

      {:ok, pid} =
        Late.start_link(ReconnectingConnection, self(),
          url: "ws://localhost:#{port}/websocket",
          reconnect_backoff: [min: 60_000, max: 60_000]
        )

      assert_receive {:connected, ^pid}
      # The server sends its frames after receiving one from the client.
      :ok = Late.call(pid, {:send, "hi"})

      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}, 0}
      assert {:disconnected, _state} = :sys.get_state(pid)
    end

    test "discards messages from the old socket" do
      {:ok, pid} =
        Late.start_link(ReconnectingConnection, self(),
          url: test_url(),
          reconnect_backoff: [min: 60_000, max: 60_000]
        )

      assert_receive {:connected, ^pid}
      {:connected, %{conn: %{socket: socket}}} = :sys.get_state(pid)

      # Both arrive before the first is handled. After the error closes the
      # connection, the second must not reach handle_info/2.
      :ok = :sys.suspend(pid)
      send(pid, {:tcp_error, socket, :econnreset})
      send(pid, {:tcp, socket, <<0x81, 5, "stale">>})
      :ok = :sys.resume(pid)

      assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnreset}, 0}
      assert {:disconnected, _state} = :sys.get_state(pid)
      refute_received {:handle_info, _message}
    end

    test "retries with backoff until the server is reachable again" do
      url = test_url()

      {:ok, pid} =
        Late.start_link(ReconnectingConnection, self(),
          url: url,
          reconnect_backoff: [min: 10, max: 20]
        )

      assert_receive {:connected, ^pid}
      set_url(pid, "ws://localhost:25")

      :ok = Late.call(pid, {:send, "error_close"})
      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}, 0}
      assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnrefused}, 1}
      assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnrefused}, 2}

      set_url(pid, url)
      assert_receive {:connected, ^pid}, 1_000

      # Connecting resets the count of failed attempts.
      :ok = Late.call(pid, {:send, "error_close"})
      assert_receive {:handle_disconnect, {:close, 1011, "Oops"}, 0}
    end

    test "stops when handle_disconnect returns :stop after failed attempts" do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} =
          Late.start_link(GiveUpConnection, {self(), 2},
            url: "ws://localhost:25",
            connect: :async,
            reconnect_backoff: [min: 10, max: 20]
          )

        assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnrefused}, 1}
        assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnrefused}, 2}
        assert_receive {:EXIT, ^pid, %Mint.TransportError{reason: :econnrefused}}
      end)
    end
  end

  describe "asynchronous connecting" do
    test "retries a failed first attempt when handle_disconnect returns :reconnect" do
      {:ok, pid} =
        Late.start_link(ReconnectingConnection, self(),
          url: "ws://localhost:25",
          connect: :async,
          reconnect_backoff: [min: 10, max: 20]
        )

      assert_receive {:handle_disconnect, %Mint.TransportError{reason: :econnrefused}, 1}

      set_url(pid, test_url())
      assert_receive {:connected, ^pid}, 1_000
    end

    test "connects after starting" do
      {:ok, _pid} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: test_url(),
          connect: :async
        )

      assert_receive {:handle_in, {:text, "Greetings!"}}
      assert_receive {:server_msg, {:text, "hi"}}
    end

    test "handles calls made before the connection is established" do
      {:ok, pid} =
        Late.start_link(
          TestConnection,
          [test_pid: self()],
          url: test_url(),
          connect: :async
        )

      assert :ok = Late.call(pid, {:test_call, "early"})
      assert_receive {:server_msg, {:text, "hi"}}
      assert_receive {:server_msg, {:text, "early"}}
    end

    test "exits with the connection error when connecting fails" do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        {:ok, pid} =
          Late.start_link(
            ConnectOnlyConnection,
            [],
            url: "ws://localhost:25",
            connect: :async
          )

        assert_receive {:EXIT, ^pid, %Mint.TransportError{reason: :econnrefused}}
      end)
    end
  end

  defp test_url do
    client_pid = :erlang.term_to_binary(self()) |> Base.encode64()

    URI.parse("ws://localhost:8888/websocket")
    |> URI.append_query(URI.encode_query(%{test_pid: client_pid}))
    |> URI.to_string()
  end

  defp set_url(pid, url) do
    :sys.replace_state(pid, fn {state_name, state} ->
      {state_name, %{state | opts: Keyword.put(state.opts, :url, url)}}
    end)
  end

  defp get_connection_state(pid) do
    case :sys.get_state(pid) do
      {:connected, state} -> state
      state -> state
    end
  end

  defp replace_connection_state(pid, fun) do
    :sys.replace_state(pid, fn
      {:connected, state} -> {:connected, fun.(state)}
      state -> fun.(state)
    end)
  end

  # Accepts one WebSocket connection, waits for the client's first frame, then
  # sends `frames` in a single write and shuts down the write side of the
  # socket. Options: `with_upgrade: true` sends `frames` with the upgrade
  # response, and `half_close: false` keeps the write side open, without which
  # the client's last data can be lost. The client's next data after `frames`
  # is sent to the test process.
  defp start_raw_websocket_server(frames, opts \\ []) do
    test_pid = self()
    with_upgrade? = Keyword.get(opts, :with_upgrade, false)
    half_close? = Keyword.get(opts, :half_close, true)

    server =
      spawn(fn ->
        {:ok, listen_socket} =
          :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true])

        {:ok, {_address, port}} = :inet.sockname(listen_socket)
        send(test_pid, {:raw_websocket_server, self(), port})

        {:ok, socket} = :gen_tcp.accept(listen_socket)
        :ok = :gen_tcp.close(listen_socket)
        {:ok, request} = recv_http_request(socket, "")

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 101 Switching Protocols\r\n",
            "Upgrade: websocket\r\n",
            "Connection: Upgrade\r\n",
            "Sec-WebSocket-Accept: ",
            websocket_accept(websocket_key(request)),
            "\r\n\r\n",
            if(with_upgrade?, do: frames, else: [])
          ])

        if not with_upgrade? do
          {:ok, _client_frame} = :gen_tcp.recv(socket, 0, 1_000)
          :ok = :gen_tcp.send(socket, frames)
        end

        if half_close?, do: :ok = :gen_tcp.shutdown(socket, :write)

        with {:ok, data} <- :gen_tcp.recv(socket, 0, 1_000),
             do: send(test_pid, {:raw_websocket_server_received, data})

        :gen_tcp.close(socket)
      end)

    receive do
      {:raw_websocket_server, ^server, port} -> port
    end
  end

  # The code of a masked close frame from the client with an empty reason.
  defp client_close_code(<<0x88, 0x82, mask::16, _::16, masked_code::16>>),
    do: Bitwise.bxor(masked_code, mask)

  defp websocket_accept(websocket_key) do
    :crypto.hash(:sha, websocket_key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
    |> Base.encode64()
  end

  defp start_split_upgrade_server(informational_responses \\ "") do
    test_pid = self()

    server =
      spawn(fn ->
        {:ok, listen_socket} =
          :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true])

        {:ok, {_address, port}} = :inet.sockname(listen_socket)
        send(test_pid, {:split_upgrade_server, self(), port})

        {:ok, socket} = :gen_tcp.accept(listen_socket)
        :ok = :gen_tcp.close(listen_socket)
        {:ok, request} = recv_http_request(socket, "")

        websocket_accept = websocket_accept(websocket_key(request))

        if informational_responses != "" do
          :ok = :gen_tcp.send(socket, informational_responses)
          Process.sleep(20)
        end

        :ok = :gen_tcp.send(socket, "HTTP/1.1 101 Switching Protocols\r\n")
        Process.sleep(100)

        _ =
          :gen_tcp.send(socket, [
            "Upgrade: websocket\r\n",
            "Connection: Upgrade\r\n",
            "Sec-WebSocket-Accept: ",
            websocket_accept,
            "\r\n\r\n"
          ])

        receive do
          :stop -> :ok
        after
          1_000 -> :ok
        end

        :gen_tcp.close(socket)
      end)

    receive do
      {:split_upgrade_server, ^server, port} -> {server, port}
    end
  end

  defp recv_http_request(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(socket, 0, 1_000) do
        {:ok, data} -> recv_http_request(socket, acc <> data)
        error -> error
      end
    end
  end

  defp websocket_key(request) do
    Enum.find_value(String.split(request, "\r\n"), fn header ->
      case String.split(header, ":", parts: 2) do
        [name, value] ->
          if String.downcase(name) == "sec-websocket-key", do: String.trim(value)

        _other ->
          nil
      end
    end)
  end
end
