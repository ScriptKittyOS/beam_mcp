# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.HTTPBodyPiecesTest do
  @moduledoc """
  What the body read holds while a body arrives in many pieces.

  Over HTTP/2 each read hands the transport one piece, and a client chooses how small a piece
  is. Until 1.0.1 the pieces were kept in a list until the body was complete: a list cell and a
  small binary for every piece, so a million one-byte DATA frames held about 56 MiB under a 1 MiB
  cap, and empty frames grew the list with nothing counted against the cap. 1.0.1 made the body
  one binary, appended in place. That fix shipped without a test of its own (a review found the
  gap); this is it.

  The adapter here hands out a body one byte at a time, or after a run of empty pieces, and at
  its last read collects garbage and reports what the reading process still holds. That is the
  thing the fix changed, and it does not depend on how a real adapter happens to group frames:
  Bandit 1.15 joins frames that arrive faster than they are read, so a test through a socket
  would pass with the list back in place.
  """
  use ExUnit.Case, async: true
  use Plug.Test

  alias BeamMCP.Transport.HTTP

  @modern "2026-07-28"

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
            description: "Echo.",
            input_schema: %{"type" => "object", "additionalProperties" => true}
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  defmodule Pieces do
    @moduledoc false
    # `%{body, at, empty, report, inner}`: `empty` reads of nothing, then `body` one byte a read,
    # over what calls itself HTTP/2. Everything else is Plug's test adapter.
    @behaviour Plug.Conn.Adapter
    alias Plug.Adapters.Test.Conn, as: T

    def wrap(%Plug.Conn{adapter: {T, inner}} = conn, body, empty, report) do
      state = %{body: body, at: 0, empty: empty, report: report, inner: inner}
      %{conn | adapter: {__MODULE__, state}}
    end

    @impl true
    def read_req_body(%{empty: n} = s, _opts) when n > 0, do: {:more, "", %{s | empty: n - 1}}

    def read_req_body(%{body: body, at: at} = s, _opts) when at < byte_size(body) - 1,
      do: {:more, binary_part(body, at, 1), %{s | at: at + 1}}

    def read_req_body(%{body: body, at: at} = s, _opts) do
      # The last piece: what the reading process holds now, garbage gone, is what the read
      # accumulated (the body so far is alive in the caller's frame).
      :erlang.garbage_collect()
      {:total_heap_size, words} = Process.info(self(), :total_heap_size)
      send(s.report, {:held_words, words})
      {:ok, binary_part(body, at, byte_size(body) - at), s}
    end

    @impl true
    def get_http_protocol(_s), do: :"HTTP/2"

    defp inner(s, fun) do
      case fun.(s.inner) do
        {:ok, body, inner} -> {:ok, body, %{s | inner: inner}}
        {:ok, inner} when is_map(inner) -> {:ok, %{s | inner: inner}}
        other -> other
      end
    end

    @impl true
    def send_resp(s, st, h, b), do: inner(s, &T.send_resp(&1, st, h, b))
    @impl true
    def send_file(s, st, h, p, o, l), do: inner(s, &T.send_file(&1, st, h, p, o, l))
    @impl true
    def send_chunked(s, st, h), do: inner(s, &T.send_chunked(&1, st, h))
    @impl true
    def chunk(s, b), do: inner(s, &T.chunk(&1, b))
    @impl true
    def inform(s, st, h), do: inner(s, &T.inform(&1, st, h))
    @impl true
    def upgrade(s, p, o), do: inner(s, &T.upgrade(&1, p, o))
    @impl true
    def push(s, p, h), do: inner(s, &T.push(&1, p, h))
    @impl true
    def get_peer_data(s), do: T.get_peer_data(s.inner)
    @impl true
    def get_sock_data(s), do: T.get_sock_data(s.inner)
    @impl true
    def get_ssl_data(s), do: T.get_ssl_data(s.inner)
  end

  # A `tools/call` whose argument pads the body to `bytes`.
  defp body(bytes) do
    request = fn pad ->
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "echo",
          "arguments" => %{"pad" => pad},
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => @modern,
            "io.modelcontextprotocol/clientCapabilities" => %{}
          }
        }
      })
    end

    request.(String.duplicate("a", bytes - byte_size(request.(""))))
  end

  # The request, read in a process of its own so what it holds is its alone; the status it was
  # answered with, and the words it held at its last read.
  defp read(body, empty) do
    test = self()

    opts =
      HTTP.init(
        catalog: Catalog,
        dispatch: fn _name, _args, _opts -> {:ok, %{}} end,
        authorize: fn _conn -> :ok end,
        allowed_origins: :any
      )

    task =
      Task.async(fn ->
        :post
        |> conn("/mcp", "")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", @modern)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "echo")
        |> Pieces.wrap(body, empty, test)
        |> HTTP.call(opts)
        |> Map.fetch!(:status)
      end)

    status = Task.await(task, 60_000)
    assert_received {:held_words, words}
    {status, words}
  end

  # A list kept one cell (two words) and one small binary (three) per piece: a million words
  # for the first case here, 400,000 for the second. One binary appended in place is held
  # outside the heap, and the heap stays where a small request leaves it. The bound sits
  # between, far from both.
  @bound_words 100_000

  test "a body that arrives a byte at a time is held as its bytes, not as a list of them" do
    {status, words} = read(body(200_000), 0)

    assert status == 200
    assert words < @bound_words, "#{words} words held at the last of 200,000 one-byte pieces"

    {_status, small} = read(body(2_000), 0)
    assert words < small + @bound_words
  end

  test "pieces of nothing, which count against no cap, are not kept" do
    {status, words} = read(body(2_000), 200_000)

    assert status == 200
    assert words < @bound_words, "#{words} words held after 200,000 empty pieces"
  end
end
