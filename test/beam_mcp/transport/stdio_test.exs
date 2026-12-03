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

  # Until 1.0.2 a line that was not JSON was answered and the next line was read. What this
  # reader could not read, another reader may have read as the start of a frame, in a spelling
  # nobody listed; so the reading ends there, as a server ends a connection after a request it
  # could not frame.
  test "a line that is not JSON is answered once, and nothing after it is read" do
    out = drive("{not json\n" <> request(2, "ping"))

    assert [err] = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert err["id"] == nil
    assert err["error"]["code"] == -32_700
    assert err["error"]["message"] == "Parse error: body is not valid JSON; reading stops here"
    # Until 0.6.0 the error carried `data: inspect(reason)` -- the decoder's struct, with the
    # client's own bytes in it. A refusal names its cause and carries nothing back.
    refute Map.has_key?(err["error"], "data")

    deep = String.duplicate("[", 2_000) <> String.duplicate("]", 2_000)

    for line <- [
          "   ",
          "\uFEFF" <> String.trim(request(1, "ping")),
          ~s({"a":1,"a":2}),
          deep,
          "{}{}"
        ] do
      out = drive(line <> "\n" <> request(2, "ping"))

      assert [only] = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1),
             inspect(binary_part(line, 0, min(byte_size(line), 30)))

      assert only["id"] == nil
      assert only["error"]["message"] =~ "reading stops here"
    end

    # A line that is JSON and not a request is one whole message to every reader: it is
    # refused, and the next line is read.
    out = drive("1\n[]\n\"Content-Length: 5\"\n" <> request(2, "ping"))

    assert [%{"id" => nil}, %{"id" => nil}, %{"id" => nil}, %{"id" => 2}] =
             out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
  end

  test "a line beyond the frame bound is refused rather than buffered" do
    out = drive(String.duplicate("x", 1_048_577) <> "\n")

    [first | rest] = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    # -32600, as the HTTP transport's 413 carries: a size bound is not a parse error.
    assert first["error"]["code"] == -32_600
    assert first["error"]["message"] == "Request line exceeds 1048576 bytes; reading stops here"

    # Until 0.6.0 this test asserted the opposite of the next line, and said why: after
    # refusing the oversized frame the loop resumed mid-line, so the remainder was read as a
    # fresh message and produced a second parse error. Now the rest of the line is drained to
    # its newline, byte by byte and never buffered, so the refusal is one line and the tail is
    # nobody's frame.
    assert rest == []

    # What the line held past the bound went unread, so nothing after it is read either
    # (until 1.0.2 the next line was).
    out = drive(String.duplicate("x", 1_048_577) <> "\n" <> request(2, "ping"))
    assert [_only] = String.split(out, "\n", trim: true)
  end

  # A reader that waits for the line feed never held this line. Until 1.0.2 it was served.
  test "a line the input ends inside is not served" do
    for input <- [
          String.trim(request(7, "ping")),
          request(1, "ping") <> String.trim(request(7, "ping")) <> "\r"
        ] do
      answers = input |> drive() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      refute Enum.any?(answers, &(&1["id"] == 7)), input
      assert List.last(answers)["error"]["message"] =~ "ended before its line feed"
    end

    # A header block the input ends inside is answered too (until 1.0.2 it was not).
    assert [only] =
             "Content-Length: 5\r\nX: a\r\n" |> drive() |> String.split("\n", trim: true)

    assert Jason.decode!(only)["error"]["message"] =~ "ended before its stated length"
  end

  describe "a legacy Content-Length block is framed exactly, or it is the last thing read" do
    # In length mode the reader skips bytes it does not decode (a header block, a refused
    # body). Whatever it cannot place exactly it must not go on reading: the bytes after it
    # would be framed by a guess, and a reader in front that guessed otherwise (a filter, an
    # audit proxy) would have seen a different stream. Until 1.0.2 three inputs went on
    # (measured over a real pipe on 1.0.1): a length that did not parse, a second
    # `Content-Length`, and an over-long header after a refused length. In each, a request
    # inside the frame was served.
    @smuggled ~s({"jsonrpc":"2.0","id":7,"method":"smuggled"})

    defp answers(input),
      do: input |> drive() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    test "a length that cannot be read exactly is answered once, and nothing after it is read" do
      for value <- [
            "-1",
            "+5",
            "05",
            "5x",
            "0x2F",
            "1e2",
            "5 5",
            "",
            "\v5",
            "٥",
            "99999999999999999999"
          ] do
        input = "Content-Length: #{value}\r\n\r\n" <> @smuggled <> "\n" <> request(2, "ping")

        assert [only] = answers(input), "Content-Length: #{inspect(value)}"
        assert only["id"] == nil
        assert only["error"]["code"] == -32_700
        assert only["error"]["message"] =~ "invalid_content_length"
      end
    end

    test "a first header line over the line bound is a length that cannot be read" do
      input =
        "Content-Length: 2" <>
          String.duplicate(" ", 1_048_577) <> "\r\n\r\n{}\n" <> @smuggled <> "\n"

      assert [only] = answers(input)
      assert only["error"]["message"] =~ "invalid_content_length"
    end

    test "a block that states its length twice is answered once, and nothing after it is read" do
      for second <- ["Content-Length: 47", "Content-Length: 2", "content-length:47"] do
        input = "Content-Length: 2\r\n#{second}\r\n\r\n{}\n" <> @smuggled <> "\n"

        assert [only] = answers(input), second
        assert only["id"] == nil
        assert only["error"]["code"] == -32_600
        assert only["error"]["message"] =~ "Content-Length"
        assert only["error"]["message"] =~ "twice"
      end
    end

    test "a second length inside a header line over the line bound is still a second length" do
      long = "Content-Length: 47" <> String.duplicate(" ", 1_048_577)
      input = "Content-Length: 2\r\n#{long}\r\n\r\n{}\n" <> @smuggled <> "\n"

      assert [only] = answers(input)
      assert only["error"]["message"] =~ "twice"
    end

    test "a header line that is not a name, a colon and a value ends the reading" do
      for line <- ["Content-Length : 47", " ", "\t", "no colon here", ": no name", "X Y: z"] do
        input = "Content-Length: 2\r\n#{line}\r\n\r\n{}\n" <> @smuggled <> "\n"

        assert [only] = answers(input), inspect(line)
        assert only["id"] == nil
        assert only["error"]["code"] == -32_700
        assert only["error"]["message"] =~ "invalid_frame_header"
      end
    end

    test "after a refused length, an over-long header does not shorten what is drained" do
      # The run's input: the frame declares one byte over the cap, one header line is itself
      # over the line bound, 200 bytes of headers follow it, and a request sits in the last
      # bytes of the declared body. Until 1.0.2 the 200 bytes were counted as body, so the
      # request was left on the pipe and served.
      tail = "\n" <> @smuggled <> "\n"
      body = String.duplicate("a", 1_048_577 - byte_size(tail)) <> tail
      long = "X-Pad: " <> String.duplicate("h", 1_048_577)
      more = "X-More: " <> String.duplicate("m", 190)

      input =
        "Content-Length: #{byte_size(body)}\r\n#{long}\r\n#{more}\r\n\r\n" <>
          body <> request(2, "ping")

      assert [first, second] = answers(input)
      assert first["error"]["message"] == "Request frame exceeds 1048576 bytes"
      assert second["id"] == 2
    end

    test "a block read exactly is served, and the loop goes on" do
      body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => "ping"})

      for head <- [
            "Content-Length: #{byte_size(body)}\r\n\r\n",
            "content-length:#{byte_size(body)}\r\n\r\n",
            "CONTENT-LENGTH: \t#{byte_size(body)} \r\n" <>
              "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n"
          ] do
        assert [framed, line] = answers(head <> body <> request(2, "ping")), inspect(head)
        assert framed["id"] == 7
        assert line["id"] == 2
      end
    end

    # A header line ends at CR LF, and so does the empty line that ends the block: the base
    # protocol as written. Until 1.0.2 a line feed alone ended either, and a reader that
    # holds to CR LF read the first frame's body as part of a header value and took the
    # second message for the frame.
    test "a header block whose lines end at a line feed alone ends the reading" do
      n = byte_size(@smuggled)

      for head <- [
            "content-length:#{n}\n\n",
            "Content-Length: #{n}\r\n\n",
            "Content-Length: #{n}\n\r\n",
            "Content-Length: #{n}\r\nX: a\n\r\n",
            "Content-Length: #{n}\r\nX: " <> String.duplicate("a", 1_048_600) <> "\n\r\n"
          ] do
        input = head <> @smuggled <> "\r\n\r\n" <> String.trim(request(2, "ping")) <> "\n"

        assert [only] = answers(input), inspect(binary_part(head, 0, min(byte_size(head), 40)))
        assert only["id"] == nil
        assert only["error"]["message"] =~ "invalid_frame_header"
      end
    end

    # Five more found by the review of the 1.0.2 candidate: the rule above held for the block
    # and not at its edges. Each was served (candidate b7259dc, StringIO and a real pipe).

    # The stated length is the frame. A body the input ends inside is not one, and a reader
    # in front that waits for the stated bytes never held a complete frame to look at.
    test "a body the input ends inside is not served" do
      for missing <- [1, 1_000] do
        input = "Content-Length: #{byte_size(@smuggled) + missing}\r\n\r\n" <> @smuggled

        assert [only] = answers(input), "#{missing} bytes short"
        assert only["id"] == nil
        assert only["error"]["code"] == -32_600
        assert only["error"]["message"] =~ "ended before its stated length"
      end

      # A length of nothing is a frame of nothing: answered as no JSON, and the loop goes on.
      assert [empty, next] = answers("Content-Length: 0\r\n\r\n" <> request(2, "ping"))
      assert empty["error"]["code"] == -32_700
      assert next["id"] == 2
    end

    # A line that names a length and is not this reader's header is some reader's header. On
    # 1.0.1 it was answered as a line that is not JSON and the loop went on by lines: the empty
    # line skipped, the body served. The candidate listed spellings, and a review found four
    # more (a Unicode space above U+00A0, a lead longer than the line bound). No list now: a
    # line that is not a message ends the reading, whatever it spells.
    test "a line that names a length in any other spelling ends the reading" do
      for head <- [
            "Content-Length : 47",
            "Content-Length\t: 47",
            " Content-Length: 47",
            "\tContent-Length: 47",
            "\uFEFFContent-Length: 47",
            "\uFEFF content-length: 47",
            <<0>> <> "Content-Length: 47",
            "\u00A0Content-Length: 47",
            "\u2028Content-Length: 47",
            "\u3000Content-Length: 47",
            "\u2003Content-Length: 47",
            "\u1680Content-Length: 47",
            "\u0085Content-Length: 47",
            "\vContent-Length: 47",
            "content-length 47",
            "CONTENT-LENGTH=47",
            "X-Other: 1",
            " Content-Length: 47" <> String.duplicate(" ", 1_048_600),
            String.duplicate(" ", 1_048_577) <> "Content-Length: 47",
            String.duplicate("\u3000", 349_526) <> "Content-Length: 47"
          ] do
        input = head <> "\r\n\r\n" <> @smuggled <> "\n" <> request(2, "ping")

        assert [only] = answers(input), inspect(binary_part(head, 0, min(byte_size(head), 40)))
        assert only["id"] == nil
        assert only["error"]["message"] =~ "reading stops here"
      end

      # The words inside a message are the message's.
      quoted = ~s({"jsonrpc":"2.0","id":5,"method":"ping","params":{"x":"Content-Length: 5"}}\n)
      assert [%{"id" => 5, "result" => _}] = answers(quoted)
    end

    # A line ends at a line feed here, with one carriage return before it or none. A reader
    # that ends a line at a carriage return alone (many do) reads a different block from
    # the same bytes: a second length, or two messages where this one read one.
    test "a carriage return that does not end its line is refused wherever it is" do
      n = byte_size(@smuggled)
      mib = String.duplicate("a", 1_048_600)

      for {block, reason} <- [
            {"Content-Length: #{n}\r\nX: a\rContent-Length: 0\r\n\r\n", "invalid_frame_header"},
            {"Content-Length: #{n}\r\nX: #{mib}\rContent-Length: 0\r\n\r\n",
             "invalid_frame_header"},
            {"Content-Length: #{n}\r\nX: a\r\r\n\r\n", "invalid_frame_header"},
            {"Content-Length: #{n}\r\r\n\r\n", "invalid_content_length"},
            {"Content-Length: #{n}\rX: a\r\n\r\n", "invalid_content_length"}
          ] do
        input = block <> @smuggled <> "\n" <> request(2, "ping")

        assert [only] = answers(input), inspect(binary_part(block, 0, min(byte_size(block), 40)))
        assert only["id"] == nil
        assert only["error"]["message"] =~ reason
      end

      # In a line too. Until 1.0.2 the candidate refused the line and read the next, and a
      # length after the carriage return made the next lines a frame's body to a reader that
      # ends a line there.
      split = ~s({"jsonrpc":"2.0",\r"id":7,"method":"smuggled"}\n)
      assert [refused] = answers(split <> request(2, "ping"))
      assert refused["id"] == nil
      assert refused["error"]["code"] == -32_600
      assert refused["error"]["message"] =~ "carriage return"

      outer = ~s({"jsonrpc":"2.0","id":2,"method":"ping","params":{"x":\n) <> @smuggled <> "\n}}"
      hidden = String.trim(request(1, "ping")) <> "\rContent-Length: #{byte_size(outer)}\r\n\r\n"
      assert [only] = answers(hidden <> outer <> "\n")
      assert only["id"] == nil

      long = String.duplicate(" ", 1_048_577) <> "\rContent-Length: #{byte_size(outer)}\r\n\r\n"
      assert [only] = answers(long <> outer <> "\n")
      assert only["id"] == nil

      # One before the line feed ends the line, as it always did.
      crlf = String.replace(request(1, "ping") <> request(2, "ping"), "\n", "\r\n")
      assert [%{"id" => 1}, %{"id" => 2}] = answers(crlf)
    end

    # The other characters some readers end a line at. U+0085, U+2028 and U+2029 unescaped in
    # a string are text to JSON, where a carriage return is not, so a line holding one is
    # one message here, as it is to a reader that splits at the line feed (the SDKs', Node's
    # readline, Java's BufferedReader); Java's Scanner and Python's splitlines read it as
    # pieces (measured). Deliberate, and said on the page: this reader does not refuse a
    # string for a character JSON allows it.
    test "U+0085, U+2028 and U+2029 inside a string are text, and the line is one message" do
      for mark <- ["\u0085", "\u2028", "\u2029"] do
        line =
          ~s({"jsonrpc":"2.0","id":7,"method":"ping","params":{"x":"a) <>
            mark <> "Content-Length: 5" <> mark <> mark <> ~s("}}\n)

        assert [%{"id" => 7, "result" => _}, %{"id" => 8, "result" => _}] =
                 answers(line <> request(8, "ping")),
               inspect(mark)

        # Outside a string it is no JSON, and the reading stops as for any such line.
        assert [only] =
                 answers(
                   ~s({"jsonrpc":"2.0",) <>
                     mark <> ~s("id":7,"method":"ping"}\n) <> request(8, "ping")
                 )

        assert only["id"] == nil
      end
    end

    # The stop was only `run/1` returning, and it returns `:ok` as it does at the end of
    # input. A host that ran it again (a supervisor restarting its child) read the rest of
    # the frame by lines. The candidate kept a mark per group leader, which a run under
    # another group leader in front of the same input did not find, and which stayed for the
    # node's life. Now a run that stops reads its input to the end and drops it: there is
    # nothing left for any run, and nothing kept.
    test "a run that stops leaves nothing of its input for a second run" do
      input = "Content-Length: -1\r\n\r\n" <> @smuggled <> "\n" <> request(2, "ping")
      {:ok, device} = StringIO.open(input, encoding: :latin1)
      original = Process.group_leader()
      Process.group_leader(self(), device)
      kept = fn -> Enum.count(:persistent_term.get(), &match?({{Stdio, _, _}, _}, &1)) end
      before = kept.()

      # What an application master is to `user`: another process in front of the same device.
      front = spawn(fn -> forward(device) end)

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        try do
          assert :ok = Stdio.run(opts())
          assert :ok = Stdio.run(opts())
          assert :ok = Task.await(Task.async(fn -> Stdio.run(opts()) end))
          Process.group_leader(self(), front)
          assert :ok = Stdio.run(opts())
        after
          Process.group_leader(self(), original)
        end
      end)

      {:ok, {rest, output}} = StringIO.close(device)
      assert [only] = output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert only["error"]["message"] =~ "invalid_content_length"
      assert rest == "", "input was left for a later run"
      assert kept.() == before, "the run kept something for the node's life"

      # A run that ended at a message's end leaves the device where a second can go on.
      {:ok, device} =
        StringIO.open(request(1, "shutdown") <> request(2, "ping"), encoding: :latin1)

      Process.group_leader(self(), device)

      try do
        assert :ok = Stdio.run(opts())
        assert :ok = Stdio.run(opts())
      after
        Process.group_leader(self(), original)
      end

      {:ok, {_rest, output}} = StringIO.close(device)

      assert [%{"id" => 1}, %{"id" => 2}] =
               output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    end

    defp forward(device) do
      receive do
        request -> send(device, request)
      end

      forward(device)
    end

    test "when the reading ends, standard error says so in one line of the package's own words" do
      input = "Content-Length: -1\r\n\r\n" <> @smuggled <> "\n"

      err = ExUnit.CaptureIO.capture_io(:stderr, fn -> assert [_only] = answers(input) end)

      assert [line] = String.split(err, "\n", trim: true)
      assert line =~ "beam_mcp: "
      assert line =~ "the rest of standard input is read and dropped"
      refute line =~ "smuggled"
    end

    # The device a host has, on the release the suite runs on. OTP 27 hands the reader
    # characters where OTP 28 and later hand it bytes, so the last two inputs are read
    # differently there (on 1.0.1 and OTP 27 each of the five had its request served; on OTP
    # 28 the first three). One assertion holds on every release: the request inside the frame
    # is not answered.
    @tag timeout: 180_000
    test "over a real pipe, no request inside a frame the reader cannot place is served" do
      line = "\n" <> @smuggled <> "\n"

      inputs = [
        {"a length that does not parse", "Content-Length: -1\r\n\r\n{}" <> line},
        {"two lengths", "Content-Length: 2\r\nContent-Length: 47\r\n\r\n{}" <> line},
        {"a header over the bound after a refused length",
         "Content-Length: 1048577\r\nX-Pad: " <>
           String.duplicate("h", 1_048_577) <>
           "\r\nX-More: m\r\n\r\n" <>
           String.duplicate("a", 1_048_577 - byte_size(line)) <> line},
        {"a length that ends inside a character",
         "Content-Length: 5\r\n\r\n{}  €" <> @smuggled <> "\n"},
        {"bytes that are not UTF-8, as many as the request behind them",
         "Content-Length: #{2 * byte_size(line)}\r\n\r\n" <>
           :binary.copy(<<0xFF>>, byte_size(line)) <> line}
      ]

      for {name, input} <- inputs do
        out = over_pipe(input <> request(2, "ping"))

        answered =
          out
          |> String.split("\n", trim: true)
          |> Enum.reject(&(&1 =~ "beam_mcp: "))
          |> Enum.map(&Jason.decode!(&1)["id"])

        refute 7 in answered, "#{name}: #{out}"
        assert nil in answered, "#{name}: #{out}"
      end
    end

    @tag timeout: 60_000
    test "over a real pipe, a frame with a character from U+0080 to U+00FF is served where bytes are counted" do
      body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => "café", "method" => "ping"})
      out = over_pipe("Content-Length: #{byte_size(body)}\r\n\r\n" <> body <> request(2, "ping"))

      answers =
        out |> String.split("\n", trim: true) |> Enum.reject(&(&1 =~ "beam_mcp: "))

      if :erlang.system_info(:otp_release) |> List.to_integer() >= 28 do
        assert Enum.map(answers, &Jason.decode!(&1)["id"]) == ["café", 2], out
      else
        # OTP 27 hands the reader characters, and for these it cannot tell one byte from two:
        # the frame is refused and is the last thing read. The same request on a line is
        # served on every release (the pipe test at the top of this file).
        assert [only] = answers, out
        assert Jason.decode!(only)["error"]["message"] =~ "could not be counted in bytes"
      end
    end

    # A line holding a byte that is not UTF-8, between two valid lines. From OTP 28 it is
    # refused and is the last thing read. On OTP 27 the device hands the byte over as its
    # Latin-1 character, and from that byte on it reads the rest of the input that way: the
    # line is served, and the valid line behind it is served with its `é` read as two
    # characters. The module's page says both; this holds each release to what it says, so
    # a patch release of OTP 27 that reads another way is seen here.
    @tag timeout: 60_000
    test "over a real pipe, a line that is not UTF-8: refused from OTP 28, and on OTP 27 read as Latin-1 with every line after it" do
      not_utf8 = ~s({"jsonrpc":"2.0","id":"caf) <> <<0xE9>> <> ~s(-2","method":"ping"}\n)
      out = over_pipe(request("café-1", "ping") <> not_utf8 <> request("café-3", "ping"))

      answers =
        out
        |> String.split("\n", trim: true)
        |> Enum.reject(&(&1 =~ "beam_mcp: "))
        |> Enum.map(&Jason.decode!/1)

      if :erlang.system_info(:otp_release) |> List.to_integer() >= 28 do
        assert [%{"id" => "café-1"}, %{"id" => nil, "error" => %{"message" => message}}] =
                 answers,
               out

        assert message =~ "reading stops here"
      else
        assert Enum.map(answers, & &1["id"]) == ["café-1", "café-2", "cafÃ©-3"], out
      end
    end
  end

  # `cat` on one end of a pipe and a separate `elixir` on the other: the device a host's stdio
  # server has. Standard error is folded in, so a caller sees the transport's own reports too.
  defp over_pipe(input) do
    dir =
      Path.join(System.tmp_dir!(), "beam_mcp-stdio-pipe-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    try do
      File.write!(Path.join(dir, "in"), input)

      File.write!(Path.join(dir, "run.exs"), """
      defmodule PipeCatalog do
        @behaviour BeamMCP.Catalog
        def capabilities, do: %{tools: [], resources: [], prompts: []}
      end

      BeamMCP.Transport.Stdio.run(catalog: PipeCatalog, dispatch: fn _, a, _ -> {:ok, a} end)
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

  test "EOF ends the loop without a response" do
    assert drive("") == ""
  end

  test "shutdown stops the loop, and input after it is not read" do
    out = drive(request(1, "shutdown") <> request(2, "ping"))

    assert [line] = String.split(out, "\n", trim: true)
    assert Jason.decode!(line)["id"] == 1
  end
end
