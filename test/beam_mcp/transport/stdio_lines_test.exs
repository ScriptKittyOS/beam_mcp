# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.StdioLinesTest do
  # `run(legacy_framing: false)`: one framing, the line, which is the framing MCP specifies.
  # The requests this transport serves are then the ones a reader of lines sees, so a filter
  # in front that reads lines sees every request served. With the length mode on (the default
  # in 1.x), a request in a `Content-Length` frame is served and a reader of lines does not
  # see it as one; the default is held unchanged here too.
  use ExUnit.Case, async: false

  alias BeamMCP.Transport.Stdio

  defmodule Catalog do
    @behaviour BeamMCP.Catalog
    @impl true
    def capabilities, do: %{tools: [], resources: [], prompts: []}
  end

  @smuggled ~s({"jsonrpc":"2.0","id":7,"method":"smuggled"})

  defp request(id, method),
    do: Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method}) <> "\n"

  defp frame(body), do: "Content-Length: #{byte_size(body)}\r\n\r\n" <> body

  test "a request in a Content-Length frame is not served; its header line is answered and the next line is" do
    body = String.trim(request(11, "ping"))
    answers = drive(frame(body) <> "\n" <> request(2, "ping"))

    # The header line is not JSON (-32700), the empty line is skipped, and the body, which
    # ends at its line feed here, is a line like any other: a line reader sees it, and so it
    # is served. Without its line feed it runs on into the next line, and neither is.
    assert [%{"id" => nil, "error" => %{"code" => -32_700}}, %{"id" => 11}, %{"id" => 2}] =
             answers

    answers = drive(frame(body) <> request(2, "ping"))
    assert [%{"id" => nil, "error" => %{"code" => -32_700}}, %{"id" => nil}] = answers
  end

  test "the frames that once ended the reading are lines, and the request after each is served" do
    for {name, input} <- [
          {"a length that does not parse", "Content-Length: -1\r\n\r\n{}\n"},
          {"two lengths", "Content-Length: 2\r\nContent-Length: 47\r\n\r\n{}\n"},
          {"a length in another spelling", "content-length : 47\r\n\r\n"}
        ] do
      answers = drive(input <> @smuggled <> "\n" <> request(2, "ping"))
      ids = Enum.map(answers, & &1["id"])
      # The request on its own line is a line: a reader of lines sees it, and it is answered
      # (an unknown method), as is the request after it.
      assert 7 in ids and 2 in ids, "#{name}: #{inspect(answers)}"
      refute stopped?(answers), name
    end
  end

  test "a line the decoder refuses is answered, and the next line is read" do
    lines = [
      String.duplicate("[", 1_000) <> String.duplicate("]", 1_000),
      ~s({"a":1,"a":2}),
      ~s({"n":#{String.duplicate("9", 5_000)}}),
      "not json"
    ]

    input =
      Enum.map_join(Enum.with_index(lines), fn {l, i} -> l <> "\n" <> request(i, "ping") end)

    answers = drive(input)

    assert Enum.map(answers, & &1["id"]) == [nil, 0, nil, 1, nil, 2, nil, 3]
    refute stopped?(answers)
  end

  test "a bare carriage return, a line past the bound and a line the input ends inside still end it" do
    # The request after each is not answered: the reading ended before it. (The line the
    # input ends inside has nothing after it, or it would not be one.)
    for {name, input} <- [
          {"a bare carriage return",
           ~s({"jsonrpc":"2.0",\r"id":1,"method":"ping"}\n) <> request(2, "ping")},
          {"a line past the bound",
           "Content-Length: " <> String.duplicate("9", 1_048_577) <> "\n" <> request(2, "ping")},
          {"a line the input ends inside", ~s({"jsonrpc":"2.0","id":1,"method":"ping"})}
        ] do
      answers = drive(input)
      assert [%{"id" => nil, "error" => %{"message" => message}}] = answers, name
      assert message =~ "reading stops here", name
    end

    # Past the bound, a line that began like a length is a line too long, not a bad length.
    [answer] = drive("Content-Length: " <> String.duplicate("9", 1_048_577) <> "\n")
    assert answer["error"]["message"] =~ "Request line exceeds"
  end

  test "by default the length mode is on, as in 1.0: the framed request is served" do
    body = String.trim(request(11, "ping"))
    answers = drive(frame(body) <> request(2, "ping"), [])
    assert Enum.map(answers, & &1["id"]) == [11, 2]
  end

  test "the option is true or false, and anything else is refused before a byte is read" do
    for bad <- [nil, :no, "false", 0] do
      assert_raise ArgumentError, ~r/:legacy_framing must be true or false/, fn ->
        drive(request(1, "ping"), legacy_framing: bad)
      end
    end
  end

  # The device a host has. Each case's answers are the requests a reader of lines sees: the
  # line `{"jsonrpc":"2.0","id":7,...}` inside the frame is answered as the line it is, and
  # the honest frame's request, which a reader of lines sees as no request, is not served.
  @tag timeout: 180_000
  test "over a real pipe, the requests answered are the ones a reader of lines sees" do
    honest = String.trim(request(11, "ping"))

    for {name, input, ids} <- [
          {"a length that does not parse", "Content-Length: -1\r\n\r\n{}\n" <> @smuggled <> "\n",
           [7, 2]},
          # The request after it runs on in the body's line: a reader of lines sees neither.
          {"an honest frame, no line feed after it", frame(honest), []},
          {"a length that ends inside a character",
           "Content-Length: 5\r\n\r\n{}  €" <> @smuggled <> "\n", [2]},
          {"bytes that are not UTF-8, then a request on its line",
           "Content-Length: 40\r\n\r\n" <>
             :binary.copy(<<0xFF>>, 20) <> "\n" <> @smuggled <> "\n", [7, 2]}
        ] do
      out = over_pipe(input <> request(2, "ping"))

      answered =
        out
        |> String.split("\n", trim: true)
        |> Enum.reject(&(&1 =~ "beam_mcp: "))
        |> Enum.map(&Jason.decode!(&1)["id"])
        |> Enum.reject(&is_nil/1)

      assert answered == ids, "#{name}: #{out}"
    end
  end

  defp stopped?(answers),
    do: Enum.any?(answers, &(to_string(get_in(&1, ["error", "message"])) =~ "reading stops here"))

  defp drive(input, more \\ [legacy_framing: false]) do
    {:ok, device} = StringIO.open(input, encoding: :latin1)
    original = Process.group_leader()
    Process.group_leader(self(), device)

    try do
      Stdio.run([catalog: Catalog, dispatch: fn _n, a, _o -> {:ok, a} end] ++ more)
    after
      Process.group_leader(self(), original)
    end

    {:ok, {_input, output}} = StringIO.close(device)
    output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
  end

  # `cat` on one end of a pipe and a separate `elixir` on the other, with the length mode off.
  defp over_pipe(input) do
    dir = BeamMCP.TestTmp.dir!("beam_mcp-stdio-lines-pipe")
    File.mkdir_p!(dir)

    try do
      File.write!(Path.join(dir, "in"), input)

      File.write!(Path.join(dir, "run.exs"), """
      defmodule PipeCatalog do
        @behaviour BeamMCP.Catalog
        def capabilities, do: %{tools: [], resources: [], prompts: []}
      end

      BeamMCP.Transport.Stdio.run(
        catalog: PipeCatalog,
        dispatch: fn _, a, _ -> {:ok, a} end,
        legacy_framing: false
      )
      """)

      paths =
        Mix.Project.build_path()
        |> Path.join("lib/*/ebin")
        |> Path.wildcard()
        |> Enum.flat_map(&["-pa", &1])

      {out, 0} =
        System.cmd("bash", ["-c", ~s(cat in | elixir "$@" run.exs), "elixir" | paths],
          cd: dir,
          stderr_to_stdout: true
        )

      out
    after
      File.rm_rf!(dir)
    end
  end
end
