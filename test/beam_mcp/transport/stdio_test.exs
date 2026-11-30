# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.StdioTest do
  @moduledoc """
  The stdio binding, driven with real bytes.

  MCP stdio framing is newline-delimited JSON-RPC. The spec at `2024-11-05`, and every
  revision since: *"Messages are delimited by newlines, and MUST NOT contain embedded
  newlines."* This module once implemented LSP framing instead, so no conformant client could
  complete a handshake; `Content-Length` is still accepted on read, and never emitted.

  These tests could not travel from the tree this package came from: the ones there drove a
  launcher binary and an umbrella root. They drive `run/1` directly instead, through
  `capture_io`, so the framing is exercised without a subprocess.
  """
  use ExUnit.Case, async: false

  alias BeamMCP.Transport.Stdio

  defmodule Catalog do
    @behaviour BeamMCP.Catalog

    @impl true
    def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

    defp all_tools do
      [
        %BeamMCP.ToolSpec{
          name: :echo,
          command_class: :observe,
          mode: :read_only,
          description: "Echo."
        }
      ]
    end
  end

  defp opts, do: [catalog: Catalog, dispatch: fn _n, a, _o -> {:ok, a} end]

  # Drive the real loop over a StringIO standing in for stdio. The group leader is what
  # `IO.binread(:stdio, _)` and `IO.binwrite(:stdio, _)` resolve to, so this exercises the
  # actual framing code rather than a reimplementation of it.
  defp drive(input) do
    {:ok, device} = StringIO.open(input, encoding: :latin1)
    original = Process.group_leader()
    Process.group_leader(self(), device)

    try do
      Stdio.run(opts())
    after
      Process.group_leader(self(), original)
    end

    {:ok, {_input, output}} = StringIO.close(device)
    output
  end

  defp request(id, method),
    do: Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method}) <> "\n"

  # A real pipe into a separate `elixir` process: the device a host's stdio server has, in the
  # mode Elixir starts it in under -noshell (unicode). The StringIO above is latin1 and cannot
  # show what that mode does to bytes. Before the transport put the device in byte mode, the
  # first request here was answered -32700, the second was lost with the buffer, and every
  # non-ASCII byte out was encoded twice.
  @tag timeout: 60_000
  test "over a real pipe, non-ASCII bytes travel both ways unchanged and no request is lost" do
    dir =
      Path.join(System.tmp_dir!(), "beam_mcp-stdio-pipe-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    try do
      input =
        Enum.map_join(
          [
            %{"jsonrpc" => "2.0", "id" => "caf\u00e9", "method" => "ping"},
            %{"jsonrpc" => "2.0", "id" => "\u20ac \u2019 \u65e5", "method" => "ping"},
            %{"jsonrpc" => "2.0", "id" => 3, "method" => "ping"}
          ],
          &(Jason.encode!(&1) <> "\n")
        )

      File.write!(Path.join(dir, "in"), input)

      script = """
      defmodule PipeCatalog do
        @behaviour BeamMCP.Catalog
        def capabilities, do: %{tools: [], resources: [], prompts: []}
      end

      BeamMCP.Transport.Stdio.run(catalog: PipeCatalog, dispatch: fn _, a, _ -> {:ok, a} end)
      """

      File.write!(Path.join(dir, "run.exs"), script)

      paths =
        Mix.Project.build_path()
        |> Path.join("lib/*/ebin")
        |> Path.wildcard()
        |> Enum.flat_map(&["-pa", &1])

      {out, 0} =
        System.cmd("bash", ["-c", ~s(exec elixir "$@" run.exs < in), "elixir" | paths],
          cd: dir,
          stderr_to_stdout: true
        )

      ids =
        out
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)
        |> Enum.map(& &1["id"])

      assert ids == ["caf\u00e9", "\u20ac \u2019 \u65e5", 3], out
      assert out =~ "caf\u00e9"
      refute out =~ <<0xC3, 0x83>>, "a byte went out encoded twice"
    after
      File.rm_rf!(dir)
    end
  end

  test "a newline-delimited request gets exactly one newline-delimited response" do
    out = drive(request(1, "initialize"))

    lines = out |> String.split("\n", trim: true)
    assert length(lines) == 1
    assert {:ok, decoded} = Jason.decode(hd(lines))
    assert decoded["id"] == 1
    assert decoded["result"]["protocolVersion"] == "2025-11-25"
  end

  test "responses are newline-delimited and never Content-Length framed" do
    out = drive(request(1, "ping"))

    refute out =~ "Content-Length"
    assert String.ends_with?(out, "\n")
    # exactly one trailing newline, so the frame boundary is unambiguous
    refute String.ends_with?(out, "\n\n")
  end

  test "two requests on separate lines produce two responses, in order" do
    out = drive(request(1, "ping") <> request(2, "ping"))

    ids = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!(&1)["id"])
    assert ids == [1, 2]
  end

  test "legacy Content-Length input is still accepted on read" do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => "ping"})
    out = drive("Content-Length: #{byte_size(body)}\r\n\r\n" <> body)

    assert [line] = String.split(out, "\n", trim: true)
    assert Jason.decode!(line)["id"] == 7
  end

  test "malformed JSON gets a parse error, and the loop keeps going" do
    out = drive("{not json\n" <> request(2, "ping"))

    [err, ok] = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert err["error"]["code"] == -32_700
    assert err["error"]["message"] == "Parse error: body is not valid JSON"
    # Until 0.6.0 the error carried `data: inspect(reason)` -- the decoder's struct, with the
    # client's own bytes in it. A refusal names its cause and carries nothing back.
    refute Map.has_key?(err["error"], "data")
    assert ok["id"] == 2
  end

  test "a line beyond the frame bound is refused rather than buffered" do
    out = drive(String.duplicate("x", 1_048_577) <> "\n")

    [first | rest] = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    # -32600, as the HTTP transport's 413 carries: a size bound is not a parse error.
    assert first["error"]["code"] == -32_600
    assert first["error"]["message"] == "Request line exceeds 1048576 bytes"

    # Until 0.6.0 this test asserted the opposite of the next line, and said why: after
    # refusing the oversized frame the loop resumed mid-line, so the remainder was read as a
    # fresh message and produced a second parse error. Now the rest of the line is drained to
    # its newline, byte by byte and never buffered, so the refusal is one line and the tail is
    # nobody's frame.
    assert rest == []
  end

  test "EOF ends the loop without a response" do
    assert drive("") == ""
  end

  test "shutdown stops the loop, and input after it is not read" do
    out = drive(request(1, "shutdown") <> request(2, "ping"))

    assert [line] = String.split(out, "\n", trim: true)
    assert Jason.decode!(line)["id"] == 1
  end
end
