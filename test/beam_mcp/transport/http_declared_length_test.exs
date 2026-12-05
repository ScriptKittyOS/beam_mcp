# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.HTTPDeclaredLengthTest do
  # A body that declares a length over the cap is refused 413 before a byte of it is read. The
  # adapter here fails the test if the body is read at all, so a 413 from it is a refusal with
  # nothing read. A length that is not one (no digits, a sign) is not judged before the read,
  # and the read's own bound still holds.
  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias BeamMCP.Transport.HTTP

  @cap 1_048_576
  @list ~s({"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}})

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities, do: %{tools: [], resources: [], prompts: []}
  end

  # Plug's test adapter, with a body read that is reported to the test and then refused.
  defmodule NoRead do
    @moduledoc false
    @behaviour Plug.Conn.Adapter
    alias Plug.Adapters.Test.Conn, as: T

    def wrap(%Plug.Conn{adapter: {T, state}} = conn, test),
      do: %{conn | adapter: {__MODULE__, {test, state}}}

    @impl true
    def read_req_body({test, _state}, _opts) do
      send(test, :body_read)
      {:error, :read_planted}
    end

    @impl true
    def send_resp({t, s}, st, h, b) do
      {:ok, body, s} = T.send_resp(s, st, h, b)
      {:ok, body, {t, s}}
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

  defp request(lengths, read? \\ false, name \\ "declared-length") do
    conn =
      :post
      |> conn("/mcp", @list)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/list")

    conn = %{conn | req_headers: conn.req_headers ++ Enum.map(lengths, &{"content-length", &1})}
    conn = if read?, do: conn, else: NoRead.wrap(conn, self())

    HTTP.call(
      conn,
      HTTP.init(
        catalog: Catalog,
        dispatch: fn _, a, _ -> {:ok, a} end,
        authorize: fn _ -> :ok end,
        allowed_origins: :any,
        server_name: name
      )
    )
  end

  test "a declared length past the cap is refused 413 with nothing read, and the connection closed" do
    for value <- [
          Integer.to_string(@cap + 1),
          Integer.to_string(16 * @cap),
          " #{@cap + 1}\t",
          String.duplicate("9", 25)
        ] do
      conn = request([value])
      assert conn.status == 413, inspect(value)
      assert get_resp_header(conn, "connection") == ["close"], inspect(value)
      assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "Request body exceeds"
      refute_received :body_read, inspect(value)
    end
  end

  test "the refusal emits the body_size class, with no bytes, since none were read" do
    # The handler is global and the suite is async: it forwards this test's server's events only.
    name = "declared-length-#{System.unique_integer([:positive])}"
    id = {__MODULE__, name}
    :ok = :telemetry.attach(id, BeamMCP.Refusal.event(), &__MODULE__.forward/4, {name, self()})

    try do
      assert request([Integer.to_string(@cap + 1)], false, name).status == 413
      assert_receive {:refused, measurements, %{class: :body_size, status: 413, code: -32_600}}
      refute Map.has_key?(measurements, :bytes)
      refute_received {:refused, _, _}
    after
      :telemetry.detach(id)
    end
  end

  def forward(_event, measurements, %{server_name: name} = metadata, {name, pid}),
    do: send(pid, {:refused, measurements, metadata})

  def forward(_event, _measurements, _metadata, _config), do: :ok

  test "any of two declared lengths past the cap is refused" do
    assert request(["10", Integer.to_string(@cap + 1)]).status == 413
    refute_received :body_read
  end

  test "a length at the cap, and a value that is no length, are left to the read" do
    for value <- [Integer.to_string(@cap), "-5", "abc", "1e9", "0x200000", ""] do
      conn = request([value])
      # The planted read refuses, so reaching it is a 400 for the read, not a 413.
      assert conn.status == 400, inspect(value)
      assert_received :body_read, inspect(value)
    end
  end

  test "an honest length under the cap is served" do
    conn = request([Integer.to_string(byte_size(@list))], true)
    assert conn.status == 200, conn.resp_body
  end
end
