# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.RefusalEventTest do
  # `[:beam_mcp, :request, :refused]`: one event for every refusal, the class in its metadata.
  # Each class the threat model names a refusal for is driven here through the transport that
  # refuses it, and the event is seen: its class, its transport, the code the client was
  # answered and, over HTTP, the status. A fault in the host's code is not a refusal and
  # emits none. No event carries a byte the client sent.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Plug.Test
  import Plug.Conn

  alias BeamMCP.Transport.{HTTP, Stdio}

  @event [:beam_mcp, :request, :refused]
  @hdr "mcp-protocol-version"
  @modern "2026-07-28"
  @cap 1_048_576

  # A string no refusal may carry back in an event: the client's own bytes.
  @secret "s3cr3t-client-bytes"

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :echo,
            command_class: :observe,
            mode: :read_only,
            description: "Takes a short word, and a string held to a costly pattern.",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "word" => %{"type" => "string", "maxLength" => 8},
                "digits" => %{"type" => "string", "pattern" => "[0-9]+[a-z]"}
              },
              "additionalProperties" => false
            }
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  # Plug's test adapter, with the body read answered as planted: an error, or a raise.
  defmodule ReadPlanted do
    @moduledoc false
    @behaviour Plug.Conn.Adapter
    alias Plug.Adapters.Test.Conn, as: T

    def wrap(%Plug.Conn{adapter: {T, state}} = conn, answer),
      do: %{conn | adapter: {__MODULE__, {answer, state}}}

    @impl true
    def read_req_body({{:raise, exception}, _state}, _opts), do: raise(exception)
    def read_req_body({{:answer, answer}, _state}, _opts), do: answer

    @impl true
    def send_resp({a, s}, st, h, b) do
      {:ok, body, s} = T.send_resp(s, st, h, b)
      {:ok, body, {a, s}}
    end

    @impl true
    def send_file({_, s}, st, h, p, o, l), do: T.send_file(s, st, h, p, o, l)
    @impl true
    def send_chunked({_, s}, st, h), do: T.send_chunked(s, st, h)
    @impl true
    def chunk({_, s}, b), do: T.chunk(s, b)
    @impl true
    def inform({_, s}, st, h), do: T.inform(s, st, h)
    @impl true
    def upgrade({_, s}, p, o), do: T.upgrade(s, p, o)
    @impl true
    def push({_, s}, p, h), do: T.push(s, p, h)
    @impl true
    def get_peer_data({_, s}), do: T.get_peer_data(s)
    @impl true
    def get_sock_data({_, s}), do: T.get_sock_data(s)
    @impl true
    def get_ssl_data({_, s}), do: T.get_ssl_data(s)
    @impl true
    def get_http_protocol({_, s}), do: T.get_http_protocol(s)
  end

  # Every test names its own server, and its handler forwards only that server's events: the
  # handler is global and the suite is async.
  setup do
    name = "refusal-#{System.unique_integer([:positive])}"
    test = self()
    id = {__MODULE__, name}

    :ok = :telemetry.attach(id, @event, &__MODULE__.forward/4, {name, test})
    on_exit(fn -> :telemetry.detach(id) end)
    %{name: name}
  end

  describe "over HTTP, every refusal class emits the one event" do
    test "a body past the size cap: :body_size, 413", %{name: name} do
      conn = post(String.duplicate(" ", @cap + 1), name)
      assert conn.status == 413
      assert seen(:body_size, :http, 413, -32_600)
    end

    test "nesting past the bound: :depth", %{name: name} do
      conn = post(String.duplicate("[", 1_000) <> String.duplicate("]", 1_000), name)
      assert conn.status == 400
      m = seen(:depth, :http, 400, -32_600)
      assert m.bytes == 2_000
    end

    test "more values than the request admits: :value_count", %{name: name} do
      zeros = Enum.join(List.duplicate("0", 20_000), ",")

      body =
        ~s({"jsonrpc":"2.0","id":1,"method":"ping","params":{"xs":[#{zeros}]}})

      conn = post(body, name)
      assert conn.status == 400
      assert seen(:value_count, :http, 400, -32_600)
    end

    test "a number past its length: :number_length", %{name: name} do
      conn =
        post(
          ~s({"jsonrpc":"2.0","id":1,"method":"ping","n":#{String.duplicate("9", 5_000)}}),
          name
        )

      assert conn.status == 400
      assert seen(:number_length, :http, 400, -32_600)
    end

    test "a repeated key: :duplicate_key, and the key is not in the event", %{name: name} do
      conn = post(~s({"#{@secret}":1,"#{@secret}":2}), name)
      assert conn.status == 400
      assert seen(:duplicate_key, :http, 400, -32_600)
    end

    test "bytes that are not JSON, an empty body, a non-object: :not_json", %{name: name} do
      assert post("{" <> @secret, name).status == 400
      assert seen(:not_json, :http, 400, -32_700)
      assert post("", name).status == 400
      assert seen(:not_json, :http, 400, -32_700).bytes == 0
      assert post(~s(["#{@secret}"]), name).status == 400
      assert seen(:not_json, :http, 400, -32_600)
    end

    test "an id that is not an id: :id", %{name: name} do
      assert post(~s({"jsonrpc":"2.0","id":true,"method":"ping"}), name).status == 400
      assert seen(:id, :http, 400, -32_600)
    end

    test "a disallowed Origin: :origin", %{name: name} do
      conn =
        ping()
        |> request(name, allowed_origins: ["https://allowed.example"])
        |> put_req_header("origin", "https://#{@secret}.example")
        |> HTTP.call(opts(name, allowed_origins: ["https://allowed.example"]))

      assert conn.status == 403
      assert seen(:origin, :http, 403, -32_600)
    end

    test "a method other than POST: :method", %{name: name} do
      conn = :get |> conn("/mcp") |> HTTP.call(opts(name))
      assert conn.status == 405
      assert seen(:method, :http, 405, -32_600)
    end

    test "a body that does not declare its length: :framing, 411", %{name: name} do
      conn = ping() |> request(name) |> put_req_header("transfer-encoding", "chunked")
      assert HTTP.call(conn, opts(name)).status == 411
      assert seen(:framing, :http, 411, -32_600)
    end

    test "a content coding: :content_coding, and a media type: :content_type", %{name: name} do
      conn = ping() |> request(name) |> put_req_header("content-encoding", "gzip")
      assert HTTP.call(conn, opts(name)).status == 415
      assert seen(:content_coding, :http, 415, -32_600)

      conn = ping() |> request(name) |> put_req_header("content-type", "text/plain")
      assert HTTP.call(conn, opts(name)).status == 415
      assert seen(:content_type, :http, 415, -32_600)

      conn = ping() |> request(name) |> delete_req_header("content-type")
      assert HTTP.call(conn, opts(name)).status == 415
      assert seen(:content_type, :http, 415, -32_600)
    end

    test "a header the body disagrees with: :header", %{name: name} do
      conn =
        ping()
        |> request(name)
        |> put_req_header("mcp-method", "tools/list")

      assert HTTP.call(conn, opts(name)).status == 400
      assert seen(:header, :http, 400)
    end

    test "the host's authorize/1 and authorize_body/2 saying no: :authorize", %{name: name} do
      capture_log(fn ->
        conn =
          ping() |> request(name) |> HTTP.call(opts(name, authorize: fn _ -> {:error, :no} end))

        assert conn.status == 403
      end)

      assert seen(:authorize, :http, 403, -32_600)

      capture_log(fn ->
        o = opts(name, authorize_body: fn _conn, _body -> {:error, :no} end)
        assert ping() |> request(name) |> HTTP.call(o) |> Map.get(:status) == 403
      end)

      assert seen(:authorize, :http, 403, -32_600)
    end

    test "a body read that fails, and one that times out: :read_failed, :read_timeout",
         %{name: name} do
      conn = ping() |> request(name) |> ReadPlanted.wrap({:answer, {:error, :closed}})
      assert HTTP.call(conn, opts(name)).status == 400
      assert seen(:read_failed, :http, 400, -32_700)

      conn = ping() |> request(name) |> ReadPlanted.wrap({:raise, %Plug.TimeoutError{}})
      assert HTTP.call(conn, opts(name)).status == 408
      assert seen(:read_timeout, :http, 408, -32_600)
    end

    test "arguments the schema does not admit: :arguments, named by the tool", %{name: name} do
      conn = call(~s({"word":"#{@secret}-far-too-long"}), name)
      assert conn.status == 200
      assert_receive {:refused, measurements, %{class: :arguments, tool: :echo} = metadata}
      refute inspect({measurements, metadata}) =~ @secret
    end

    test "a pattern check past the work its length allows: :pattern_cost", %{name: name} do
      conn = call(~s({"digits":"#{String.duplicate("7", 200_000)}"}), name)
      assert conn.status == 200
      assert_receive {:refused, measurements, %{class: :pattern_cost, tool: :echo} = metadata}
      # The argument is digits, so it is looked for by shape, not by text: a timestamp or the
      # server's unique name can carry "7777" by chance (one CI run's monotonic_time did). The
      # event is exactly these fields, and none of them can carry the argument.
      assert metadata == %{server_name: name, tool: :echo, class: :pattern_cost}
      assert [:monotonic_time, :system_time] = measurements |> Map.keys() |> Enum.sort()
      assert Enum.all?(Map.values(measurements), &is_integer/1)
    end

    test "a fault in the host's code is not a refusal: no event", %{name: name} do
      capture_log(fn ->
        conn =
          ping() |> request(name) |> HTTP.call(opts(name, authorize: fn _ -> raise "down" end))

        assert conn.status == 500
      end)

      refute_receive {:refused, _, _}, 50
    end

    test "a request served emits none", %{name: name} do
      assert call(~s({"word":"short"}), name).status == 200
      refute_receive {:refused, _, _}, 50
    end
  end

  describe "over stdio, every refusal class it can meet emits the one event" do
    # A line the decoder refuses ends the input (what follows it cannot be framed by more than
    # a guess), so each is its own run.
    test "the decoder's classes", %{name: name} do
      for {line, class} <- [
            {String.duplicate("[", 1_000) <> String.duplicate("]", 1_000), :depth},
            {~s({"#{@secret}":1,"#{@secret}":2}), :duplicate_key},
            {~s({"n":#{String.duplicate("9", 5_000)}}), :number_length},
            {"{" <> @secret, :not_json}
          ] do
        drive_stdio(line <> "\n", name)
        assert seen(class, :stdio, nil)
      end
    end

    test "an id that is not an id and a non-object, and the line after each is served",
         %{name: name} do
      output =
        drive_stdio(
          ~s({"jsonrpc":"2.0","id":true,"method":"ping"}\n["#{@secret}"]\n) <>
            ~s({"jsonrpc":"2.0","id":9,"method":"ping"}\n),
          name
        )

      assert seen(:id, :stdio, nil, -32_600)
      assert seen(:not_json, :stdio, nil, -32_600)
      assert output =~ ~s("id":9)
    end

    test "a line past the size cap: :body_size", %{name: name} do
      drive_stdio(String.duplicate(" ", @cap + 1) <> "\n", name)
      assert seen(:body_size, :stdio, nil, -32_600)
    end

    test "a line the reader cannot frame: :framing", %{name: name} do
      drive_stdio(~s({"jsonrpc":"2.0","id":1,"method":"ping"}), name)
      assert seen(:framing, :stdio, nil)
    end

    test "more values than the request admits: :value_count", %{name: name} do
      zeros = Enum.join(List.duplicate("0", 20_000), ",")

      drive_stdio(
        ~s({"jsonrpc":"2.0","id":1,"method":"ping","params":{"xs":[#{zeros}]}}) <> "\n",
        name
      )

      assert seen(:value_count, :stdio, nil, -32_600)
    end
  end

  test "a refusal carries the server's name, and the core's default when none is given" do
    assert BeamMCP.Refusal.server_name(server_name: "named") == "named"

    assert BeamMCP.Refusal.server_name([]) ==
             BeamMCP.Server.new(catalog: Catalog, dispatch: fn _, _, _ -> {:ok, %{}} end).server_name
  end

  test "the classes are atoms this package writes, and the event's name is one" do
    assert BeamMCP.Refusal.event() == @event

    for reason <- [{:nesting, 1, 1}, {:duplicate_key, @secret}, {:number_too_long, 1}, @secret],
        do: assert(is_atom(BeamMCP.Refusal.class(reason)))
  end

  @doc false
  def forward(_event, measurements, metadata, {name, test}) do
    if metadata[:server_name] == name, do: send(test, {:refused, measurements, metadata})
  end

  # The event for `class`, received: its transport, status and code as given (a nil status is
  # stdio's, which has none), and no byte of the client's in it. Its measurements, returned.
  defp seen(class, transport, status, code \\ nil) do
    assert_receive {:refused, measurements, %{class: ^class} = metadata}
    assert metadata.transport == transport
    assert Map.get(metadata, :status) == status
    if code, do: assert(metadata.code == code)
    assert is_integer(measurements.system_time) and is_integer(measurements.monotonic_time)
    if transport == :http, do: assert(is_integer(measurements.duration))
    refute inspect({measurements, metadata}) =~ @secret
    measurements
  end

  defp ping, do: ~s({"jsonrpc":"2.0","id":1,"method":"ping"})

  defp request(body, _name, _opts \\ []) do
    :post
    |> conn("/mcp", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header(@hdr, @modern)
    |> put_req_header("mcp-method", "ping")
  end

  defp post(body, name), do: body |> request(name) |> HTTP.call(opts(name))

  defp call(arguments, name) do
    body =
      ~s({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo",) <>
        ~s("arguments":#{arguments},"_meta":{"io.modelcontextprotocol/protocolVersion":"#{@modern}",) <>
        ~s("io.modelcontextprotocol/clientCapabilities":{}}}})

    :post
    |> conn("/mcp", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header(@hdr, @modern)
    |> put_req_header("mcp-method", "tools/call")
    |> put_req_header("mcp-name", "echo")
    |> HTTP.call(opts(name))
  end

  defp opts(name, more \\ []) do
    [
      catalog: Catalog,
      dispatch: fn _n, _a, _o -> {:ok, %{"ok" => true}} end,
      authorize: fn _conn -> :ok end,
      allowed_origins: :any,
      server_name: name
    ]
    |> Keyword.merge(more)
    |> HTTP.init()
  end

  # The transport's refusals go to standard output; a halt's report to standard error, which is
  # not captured (the transport puts that device in latin1 mode: see value_count_test.exs).
  defp drive_stdio(input, name) do
    {:ok, device} = StringIO.open(input, encoding: :latin1)
    original = Process.group_leader()
    Process.group_leader(self(), device)

    try do
      Stdio.run(
        catalog: Catalog,
        dispatch: fn _n, _a, _o -> {:ok, %{"ok" => true}} end,
        server_name: name
      )
    after
      Process.group_leader(self(), original)
    end

    {:ok, {_input, output}} = StringIO.close(device)
    output
  end
end
