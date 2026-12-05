defmodule Late.Options do
  @moduledoc false

  @schema NimbleOptions.new!(
            url: [
              type: {:custom, __MODULE__, :validate_url, []},
              required: true,
              doc: "WebSocket URL using the ws or wss scheme"
            ],
            headers: [
              type: {:list, {:tuple, [:string, :string]}},
              doc: "request headers sent during the WebSocket upgrade"
            ],
            connect: [
              type: {:in, [:sync, :async]},
              doc: "whether start_link/3 waits for the connection to be established"
            ],
            connect_timeout: [
              type: :non_neg_integer,
              doc: "timeout in milliseconds for the complete connection handshake"
            ],
            reconnect_backoff: [
              type: :keyword_list,
              keys: [min: [type: :non_neg_integer], max: [type: :non_neg_integer]],
              doc: "minimum and maximum delay in milliseconds between reconnect attempts"
            ],
            mint_opts: [
              type: :keyword_list,
              doc: "options passed to Mint.HTTP1.connect/4"
            ],
            websocket_opts: [
              type: :keyword_list,
              doc: "options passed to Mint.WebSocket.upgrade/5"
            ],
            name: [
              type: {:custom, __MODULE__, :validate_name, []},
              doc: "process registration name"
            ],
            hibernate_after: [
              type: {:or, [:non_neg_integer, {:in, [:infinity]}]},
              doc: "inactivity timeout passed to :gen_statem.start_link/4"
            ],
            debug: [
              type: :any,
              doc: "debug options passed to :gen_statem.start_link/4"
            ],
            spawn_opt: [
              type: {:list, :any},
              doc: "spawn options passed to :gen_statem.start_link/4"
            ]
          )

  def validate!(options) do
    _ = NimbleOptions.validate!(options, @schema)
    options
  end

  @doc false
  def validate_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil}}
      when scheme in ["ws", "wss"] and is_binary(host) and host != "" ->
        {:ok, url}

      {:ok, %URI{scheme: scheme}} when scheme not in ["ws", "wss"] ->
        {:error, "expected URL scheme to be ws or wss"}

      {:ok, %URI{host: host}} when not is_binary(host) or host == "" ->
        {:error, "expected URL to include a host"}

      {:ok, %URI{userinfo: userinfo}} when not is_nil(userinfo) ->
        {:error, "WebSocket URL must not include user information"}

      {:ok, %URI{fragment: fragment}} when not is_nil(fragment) ->
        {:error, "WebSocket URL must not include a fragment"}

      {:error, reason} ->
        {:error, "expected a valid URL, got: #{inspect(reason)}"}
    end
  end

  def validate_url(_url), do: {:error, "expected a string"}

  @doc false
  def validate_name(nil), do: {:ok, nil}
  def validate_name(name) when is_atom(name), do: {:ok, name}
  def validate_name({:global, _term} = name), do: {:ok, name}
  def validate_name({:via, module, _term} = name) when is_atom(module), do: {:ok, name}

  def validate_name(_name) do
    {:error, "expected nil, an atom, {:global, term}, or {:via, module, term}"}
  end
end
