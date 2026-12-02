# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Transport.HTTPBanditTest do
  @moduledoc """
  The transport against a REAL LISTENER, on a real socket, with real pipelining.

  Everything else in this suite drives `call/2` through `Plug.Test`, which builds a conn from an
  in-memory binary: there is no connection, so there is nothing that can be left in a state the
  next request inherits, and `read_body/2` is a `:binary.part` that can neither block nor fail.
  Two gaps in slice 002's findings (internal) are recorded there as not closable
  without this instrument. This file stands it up and closes the one the owner scoped in.

  WHAT IS ACTUALLY WRONG, measured on this tree rather than carried over. A refusal issued
  before `read_body_bounded/1` answers on a conn whose request body has not been read. Bandit
  then runs `ensure_completed/1` (`deps/bandit/lib/bandit/http1/socket.ex:578`) and DRAINS that
  body on the server's behalf -- up to the 8_000_000-byte cap in
  `do_read_content_length_data!/4` (:249), waiting up to its 15_000 ms read timeout (:251).
  So the server reads a body it has already decided not to read, for a caller it has already
  refused, on a path `authorize/1` may leave unauthenticated. Above the cap the drain fails and
  the connection is dropped with nothing said to the client.

  Both halves are measured in slice 003's record `probe-d-bandit-drain-limits.txt` (internal):

      authorize 403, 9000160-byte body            responses=1  socket=closed
        ...with  ** (Bandit.HTTPError) Unable to read remaining data in request body
      authorize 403, declares +5MB, sends 160     responses=1  socket=open
      200, two pipelined                          responses=2  socket=open

  A response header of `connection: close` is what declines the drain: Bandit's
  `handle_keepalive/3` (:487-500) reads it, sets `keepalive: false`, and
  `ensure_completed(%{keepalive: false})` returns without reading anything (:579). So this is
  pinned BY EFFECT -- the socket state the server leaves the client in -- and not by the
  presence of a header string.

  A CORRECTION TO THE FINDING THIS WORK CAME FROM, recorded rather than quietly worked around.
  Slice 002 lane s3 measured `second-request-answered=False` for a pre-read refusal. On
  bandit 1.12.5 / thousand_island 1.5.0 that does NOT reproduce at ordinary body sizes: the
  drain succeeds and the second pipelined request IS answered
  (slice 003's record `probe-d-bandit-drain.txt` (internal), three body sizes up to 1 MB,
  all `responses=2`). The defect
  is real; the symptom named for it was not the one this adapter shows.

  `async: false` on purpose -- these bind a listening socket and read raw bytes off it.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias BeamMCP.Transport.HTTP

  @modern "2026-07-28"
  @vkey "io.modelcontextprotocol/protocolVersion"

  # Enough over bandit's 8_000_000-byte drain cap that the drain cannot complete.
  @over_drain_cap 9_000_000
  # Declared but never sent, so the drain blocks on a client that will not finish. The bytes
  # are never written, so this is cheap.
  @declared_but_unsent 5_000_000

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
          description: "Echo.",
          input_schema: %{"type" => "object", "properties" => %{}, "additionalProperties" => true}
        }
      ]
    end
  end

  # -- the listener -------------------------------------------------------------------------

  # `extra` is the Plug's options; `bandit` is the listener's own (e.g. `http_2_options:`).
  defp listen(extra, bandit \\ []) do
    plug_opts =
      Keyword.merge(
        [
          catalog: Catalog,
          dispatch: fn _n, a, _o -> {:ok, a} end,
          authorize: fn _conn -> :ok end,
          allowed_origins: :any
        ],
        extra
      )

    spec =
      Supervisor.child_spec(
        {Bandit, [plug: {HTTP, plug_opts}, port: 0, ip: :loopback, startup_log: false] ++ bandit},
        id: {Bandit, make_ref()}
      )

    pid = start_supervised!(spec)
    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    port
  end

  # ONE connection, everything written in ONE send, which is what pipelining is. Writing the
  # second request only after reading the first response would test nothing: the point is that
  # its bytes are already on the wire when the server decides what to do with the connection.
  #
  # `expect` is how many complete HTTP responses this exchange is waiting for. It is what the
  # read terminates on, and it is not a guess: every response this adapter sends carries a
  # `content-length`, so "complete" is decidable from the bytes rather than from a clock.
  #
  # Returns the bytes AND whether the server closed the connection or left it open, because
  # the socket state is the effect this file exists to measure.
  #
  # ------------------------------------------------------------------------------------------
  # WHY THE SOCKET IS `active: true` AND THE WRITE RUNS IN ITS OWN PROCESS. This is the fix, and
  # it is not a timeout change. Measured, not reasoned about.
  #
  # The 9 MB case: the server refuses on the headers, writes a 297-byte 403, and closes with
  # ~9 MB still unread, so the peer sends an RST. What that RST destroys is the question.
  #
  # slice 006's record `probe-drain-mechanism.txt` (internal), 40 runs per variant, reporting
  # `{bytes received, recv reason, send result, saw the 403?}`:
  #
  #     A  send everything, then read (what this file did)   29x {297, :closed, :ok, true}
  #                                                          11x {0, :closed, :ok, false}
  #     B  A, plus show_econnreset: true                     21x {297, :closed, ...}
  #                                                          11x {297, :econnreset, ...}
  #                                                           8x {0, :econnreset, :ok, false}
  #     C  passive recv concurrent with the write            40x {297, :closed, :ok, true}
  #     D  C, plus show_econnreset: true                     25x {297, :econnreset, ...}
  #                                                          15x {297, :closed, ...}
  #
  # So the bytes are LOST, not late: 11 of 40 reads saw ZERO bytes and reported the connection
  # ended. No timeout branch is taken and no buffer is partial, which is why slice 003's repair
  # -- one 700 ms window split into 10_000 + 700 -- reduced the rate and left the mechanism.
  # `show_econnreset: true` only renames the error (B); it does not save the data.
  #
  # Reading concurrently with the write (C, D) lost nothing in 80 idle runs. It was NOT enough:
  # slice 006's record `probe-rate-mc8-load32-passive.txt` (internal) is 40 suites at `--max-cases 8` with 32 busy loops
  # alongside, and 6 of them still ended with `0 complete response(s)` and `0 byte(s) read`. A
  # PASSIVE socket keeps received bytes inside the port, and a failing `gen_tcp:send` destroys
  # the port -- so a reader that has not yet been SCHEDULED to call `recv` loses them, which is
  # exactly what CPU starvation produces.
  #
  # `active: true` moves them out of reach: the driver posts `{:tcp, sock, data}` into this
  # process's MAILBOX as the kernel delivers it, without this process running, and a message in
  # a mailbox cannot be taken back by a port dying. The driver also posts `{:tcp_error, sock,
  # :econnreset}` and `{:tcp_closed, sock}` AFTER the data it already read, and the mailbox is
  # FIFO, so "the connection ended" can never be observed before bytes that preceded it.
  #
  # `show_econnreset: true` is kept so that "the peer reset us" and "the peer closed cleanly"
  # are distinguishable in the message when a read does end early. Both mean the server ended
  # the connection, so both answer `:closed`.
  # ------------------------------------------------------------------------------------------
  # AND WHY A DESTROYED EXCHANGE IS REPEATED RATHER THAN REPORTED. `active: true` took the loss
  # from 11/40 to 3/60 and did not remove it, because the last of it is not on this side of the
  # wire at all.
  #
  # slice 006's record `probe-loss-site.txt` (internal) separates the three places the 297 bytes could go. The plug's
  # `authorize` callback messages the test process, so "the server never answered" is
  # distinguishable from "the answer did not arrive". 60 runs under 32 busy loops:
  #
  #     57x  {297, :econnreset, ..., authorize ran: true}
  #      3x  {0,   :econnreset, ..., authorize ran: true}
  #
  # The server decided and wrote its refusal in 60 of 60. Three of those refusals never reached
  # the client. The server closes with ~9 MB unread, which makes Linux abort the connection with
  # an RST instead of a FIN, and an RST discards whatever of the response had not yet been
  # transmitted. slice 006's record `probe-write-shape.txt` (internal) shows the write shape does not govern it either --
  # 120 runs in one 9 MB send lost 0, 120 runs in 64 KB chunks lost 5, on the same loaded machine.
  #
  # So the residue is a lost segment, and NO read logic can recover it. What the harness can do
  # is refuse to call it a measurement. `{0, :econnreset}` is not an observation of the server;
  # it is the absence of one. Reporting it as `{"", :closed}` was the old defect. Reporting it as
  # a failed `assert bytes =~ "HTTP/1.1 403"` is the SAME LIE WITH THE SIGN FLIPPED: a sentence
  # about the server, for bytes the server did send.
  #
  # An exchange that produced no measurement is therefore repeated on a fresh connection, and the
  # repeat is announced on stderr rather than hidden. This is not a retry of a failed assertion:
  # the predicate is protocol-determined -- the connection ended with fewer than `expect`
  # complete responses -- and it is decided before any assertion runs. A server that genuinely
  # never answers fails every attempt and raises, so nothing is masked; slice 006's record `green-mutation-under-load.txt` (internal)
  # is the check that says so, with every killed mutant still scoring what the record scores.
  #
  # @attempts is derived from the measured loss: 5% at its worst leaves 5 attempts at 3e-7.
  @attempts 5
  @connect_ms 5_000
  @write_ms 15_000

  defp exchange(port, bytes_to_send, expect), do: exchange(port, bytes_to_send, expect, 1)

  defp exchange(port, bytes_to_send, expect, attempt) do
    {:ok, sock} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        port,
        [:binary, active: true, packet: :raw, show_econnreset: true],
        @connect_ms
      )

    # The send result is not asserted: a server that answers and closes while a large body is
    # still being written makes `{:error, :closed}` here a correct outcome, not a failure.
    # What the test reads is what came back.
    me = self()
    writer = spawn(fn -> send(me, {:written, self(), :gen_tcp.send(sock, bytes_to_send)}) end)

    result = collect(sock, "", expect)

    receive do
      {:written, ^writer, _} -> :ok
    after
      @write_ms -> :ok
    end

    :gen_tcp.close(sock)

    case result do
      {:aborted, reason, acc} when attempt < @attempts ->
        IO.puts(
          :stderr,
          "http_bandit_test: exchange #{attempt}/#{@attempts} produced no measurement " <>
            "(#{inspect(reason)} after #{complete_responses(acc)}/#{expect} complete " <>
            "responses, #{byte_size(acc)} bytes). Repeating on a fresh connection."
        )

        exchange(port, bytes_to_send, expect, attempt + 1)

      {:aborted, reason, acc} ->
        raise aborted(reason, acc, expect, attempt)

      {:unanswered, acc} ->
        raise unanswered(acc, expect)

      {bytes, state} ->
        {bytes, state}
    end
  end

  # THE READ TERMINATES ON THE PROTOCOL, NOT ON A SILENCE.
  #
  # `collect/3` reads until `expect` COMPLETE responses have been parsed out of the buffer --
  # status line, headers, and the `content-length` bytes that follow -- or until the server ends
  # the connection. A timeout here is never a verdict: it raises, because a harness that could
  # not finish reading has not measured anything, and neither has one whose bytes were destroyed
  # under it.
  #
  # WHAT THE PREVIOUS SHAPE GOT WRONG, and it is not the number. `drain/2` terminated on elapsed
  # silence in both directions: `{:error, :timeout} -> {acc, :open}` and
  # `{:error, :closed} -> {acc, :closed}`, over whatever was in `acc`, INCLUDING NOTHING. An
  # empty buffer was reported as a measurement and every assertion downstream was made against
  # bytes that had never arrived -- so the failure surfaced as `assert bytes =~ "HTTP/1.1 403"`,
  # a sentence about the server, for a fault entirely on this side of the wire.
  @read_ms 10_000

  defp collect(sock, acc, expect) do
    if complete_responses(acc) >= expect do
      settle(sock, acc)
    else
      receive do
        {:tcp, ^sock, data} ->
          collect(sock, acc <> data, expect)

        {:tcp_error, ^sock, reason} ->
          {:aborted, reason, acc}

        {:tcp_closed, ^sock} ->
          {:unanswered, acc}
      after
        @read_ms ->
          raise """
          No further bytes for #{@read_ms} ms with #{complete_responses(acc)} complete \
          response(s) out of #{expect}. #{byte_size(acc)} byte(s) were read.

          This is a stuck read, not a verdict about the connection.
          """
      end
    end
  end

  defp aborted(reason, acc, expect, attempts) do
    """
    #{attempts} exchange(s) in a row were aborted before a measurement existed. The last ended \
    (#{inspect(reason)}) after #{complete_responses(acc)} complete response(s) out of \
    #{expect}, having read #{byte_size(acc)} byte(s): \
    #{inspect(acc, limit: 400, printable_limit: 400)}

    One aborted exchange is a lost segment and is repeated. #{attempts} of them is not, and it \
    is reported here rather than turned into an assertion about bytes nobody received.
    """
  end

  # A CLEAN CLOSE IS NEVER REPEATED, AND THAT DISTINCTION IS THE WHOLE OF ROUND 1's FINDING B2.
  #
  # The repeat used to fire on `{:tcp_closed, ...}` too. Round 1 lane m built a listener that
  # stays silent on four connections and answers on the fifth, and the suite PASSED -- an
  # intermittently broken server laundered into a green run by the very mechanism added to stop
  # a false verdict. Repeating a silence is indistinguishable from believing it away.
  #
  # A FIN and an RST are different statements and the harness now reads them as different. The
  # server closing cleanly having answered nothing is the server saying it has nothing to say:
  # a measurement, and a damning one. Only an ABORT can destroy a response that was written,
  # which is what slice 006's record `probe-loss-reason.txt` (internal) measures against the
  # real listener -- every genuine loss arrives as `:econnreset`, never as a clean close.
  defp unanswered(acc, expect) do
    """
    The server closed the connection without answering: #{complete_responses(acc)} complete \
    response(s) out of #{expect}, #{byte_size(acc)} byte(s) read: \
    #{inspect(acc, limit: 400, printable_limit: 400)}

    This is NOT repeated. A clean close is the server's answer, not a lost one -- only an abort \
    can destroy a response already written. Repeating this would turn an intermittently silent \
    server into a passing suite.
    """
  end

  # WHETHER THE SERVER CLOSED IS ONLY ASKED ONCE THE RESPONSES ARE ALREADY COMPLETE, and that
  # ordering is what makes the remaining window safe. TCP delivers a FIN in order, behind the
  # bytes that preceded it, and the driver posts `{:tcp_closed, ...}` after the `{:tcp, ...}`
  # messages it already posted -- so a server that closes after answering has already queued its
  # FIN by the time the last byte of the last response is in hand. This window is not racing the
  # response bytes; it is racing only the server's own close syscall.
  #
  # It is still a window, and it is named as one. `:open` is the ABSENCE of an event and cannot
  # be decided any other way over a socket. What it can no longer do is report a verdict over a
  # buffer that is empty or short, which is the defect this replaces.
  #
  # Anything that arrives during it is kept, so `responses/1` still counts everything the server
  # sent and an assertion on that count is not made vacuous by `expect`.
  @hold_ms 700

  defp settle(sock, acc) do
    receive do
      {:tcp, ^sock, data} -> settle(sock, acc <> data)
      {:tcp_closed, ^sock} -> {acc, :closed}
      {:tcp_error, ^sock, _reason} -> {acc, :closed}
    after
      @hold_ms -> {acc, :open}
    end
  end

  # A response is complete when its `content-length` bytes have arrived. Every response this
  # adapter sends declares one, so this needs no chunked-encoding limb; a response without one
  # simply never counts as complete and the read raises rather than guessing.
  defp complete_responses(bytes), do: complete_responses(bytes, 0)

  defp complete_responses(bytes, n) do
    with ["HTTP/1.1 " <> _ = head, rest] <- String.split(bytes, "\r\n\r\n", parts: 2),
         {:ok, len} <- content_length(head),
         true <- byte_size(rest) >= len do
      complete_responses(binary_part(rest, len, byte_size(rest) - len), n + 1)
    else
      _ -> n
    end
  end

  defp content_length(head) do
    head
    |> String.downcase()
    |> String.split("\r\n")
    |> Enum.find_value(:error, fn
      "content-length:" <> v -> {:ok, String.to_integer(String.trim(v))}
      _ -> nil
    end)
  end

  defp responses(bytes), do: length(String.split(bytes, "HTTP/1.1 ")) - 1

  # A raw listener with a scripted reply, so the harness's own reading can be given inputs the
  # adapter under test cannot be made to produce on demand. CONVENTIONS.md: an anchor that
  # cannot move under the mutation carries no information, and the two tests at the bottom of
  # this file are the anchors for everything above -- without them the read logic is argued in
  # a comment and pinned by nothing.
  defp fake_listener(handler) do
    {:ok, lsock} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true, ip: :loopback])

    {:ok, lport} = :inet.port(lsock)

    spawn(fn -> accept_forever(lsock, handler) end)
    on_exit(fn -> :gen_tcp.close(lsock) end)
    lport
  end

  defp accept_forever(lsock, handler) do
    case :gen_tcp.accept(lsock) do
      {:ok, sock} ->
        spawn(fn -> handler.(sock) end)
        accept_forever(lsock, handler)

      {:error, _closed} ->
        :ok
    end
  end

  defp closes?(bytes), do: bytes |> String.downcase() |> String.contains?("connection: close")

  # `declared` is the Content-Length the request announces; `body` is what is actually written.
  # Passing a `declared` larger than the body is how a slow or truncated client is simulated
  # without writing megabytes.
  defp req(method, body, opts \\ []) do
    declared = Keyword.get(opts, :declared, byte_size(body))
    extra = Keyword.get(opts, :headers, [])
    header_lines = Enum.map_join(extra, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    "#{method} /mcp HTTP/1.1\r\n" <>
      "host: localhost\r\n" <>
      "content-type: application/json\r\n" <>
      "content-length: #{declared}\r\n" <>
      "mcp-protocol-version: #{@modern}\r\n" <>
      "mcp-method: tools/call\r\n" <>
      "mcp-name: echo\r\n" <> header_lines <> "\r\n" <> body
  end

  defp call_json(id, pad \\ 0) do
    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{
        "name" => "echo",
        "arguments" => %{},
        "_meta" => %{@vkey => @modern, "io.modelcontextprotocol/clientCapabilities" => %{}}
      },
      "pad" => String.duplicate("x", pad)
    })
  end

  defp good_post(id), do: req("POST", call_json(id))

  # An unfinished body on a request that will be refused before the body read. The bytes are
  # never sent, so the server is left draining a client that will not finish.
  defp unfinished(method, headers \\ []) do
    body = call_json(1)
    req(method, body, declared: byte_size(body) + @declared_but_unsent, headers: headers)
  end

  # -- the controls, which are what make the rest mean anything ------------------------------

  describe "a live listener: what a refusal does to the connection" do
    test "an ordinary 200 keeps the connection and answers the pipelined second request" do
      # THE FIRST CONTROL. Without it every assertion below is satisfied by a server that
      # closes on everything, which is a different bug wearing the fix's clothes.
      port = listen([])

      {bytes, state} = exchange(port, good_post(1) <> good_post(2), 2)

      assert responses(bytes) == 2
      assert state == :open
      refute closes?(bytes)
      assert String.contains?(bytes, "\"id\":1")
      assert String.contains?(bytes, "\"id\":2")
    end

    test "a refusal AFTER the body has been read keeps the connection" do
      # THE SECOND CONTROL, and the one that pins the SPLIT rather than the behaviour on
      # either side of it. A parse error is a refusal like any other, but the body is already
      # read by the time it is issued, so there is nothing left on the wire and no reason to
      # end the connection. If `connection: close` were applied to every refusal instead of to
      # the ones in front of the body read, this is the test that fails.
      port = listen([])

      bad_json = "{not json"

      {bytes, state} = exchange(port, req("POST", bad_json) <> good_post(2), 2)

      assert String.contains?(bytes, "HTTP/1.1 400")
      assert responses(bytes) == 2
      assert state == :open
      refute closes?(bytes)
    end

    # THE POPULATION IS DERIVED, NOT LISTED, per CONVENTIONS.md's "every place a mechanism
    # reads the same kind of input is one mechanism". The set is the steps of `before_body/2`
    # in `lib/beam_mcp/transport/http.ex`, and it was derived with:
    #
    #     $ grep -n 'defp before_body' -A 10 lib/beam_mcp/transport/http.ex
    #     $ grep -n '{:refused,' lib/beam_mcp/transport/http.ex
    #
    # The first shows the steps on the near side of the body read and the read itself; the
    # second lists every refusal site in the module, to be placed against those steps. Three of
    # the second grep's fourteen hits are not sites -- the comment quoting itself, `handle/2`'s
    # `else`, and `before_body/2`'s own close -- so the hits are read, not counted.
    #
    # SEVEN sites are at or before the read: the Origin 403, the 405, `authorize/1`'s 500, its
    # 403 and its contract-violation 403, and `read_body_bounded/1`'s own 413 and 400. Exactly
    # one, the 413, already closed. The brief this work came from named three.
    #
    # A case per STEP, with the sites named, because a step is what a future change adds -- and
    # a step added to `before_body/2` inherits the behaviour without needing a new finding.

    test "an Origin refusal ends the connection instead of draining the body it refused" do
      port = listen(allowed_origins: ["https://good.example"])

      {bytes, state} =
        exchange(port, unfinished("POST", [{"origin", "https://evil.example"}]), 1)

      assert String.contains?(bytes, "HTTP/1.1 403")
      assert closes?(bytes)
      # THE EFFECT, which is what makes this an anchor rather than a string check: the server
      # ends the connection instead of reading megabytes for a caller it just refused. Without
      # the header Bandit keeps the connection and drains, and this reads `:open`.
      assert state == :closed
    end

    test "an authorize refusal ends the connection instead of draining the body it refused" do
      port = listen(authorize: fn _conn -> {:error, :nope} end)

      {bytes, state} = exchange(port, unfinished("POST"), 1)

      assert String.contains?(bytes, "HTTP/1.1 403")
      assert closes?(bytes)
      assert state == :closed
    end

    test "an authorize that raises ends the connection instead of draining the body" do
      # The 500 limb: a different `{:refused, ...}` site in the same step, and the limb slice
      # 002's lane s3 probed.
      port = listen(authorize: fn _conn -> raise "authorize exploded" end)

      {bytes, state} = exchange(port, unfinished("POST"), 1)

      assert String.contains?(bytes, "HTTP/1.1 500")
      assert closes?(bytes)
      assert state == :closed
    end

    test "an authorize breaking its contract ends the connection instead of draining" do
      # The third `{:refused, ...}` site in the same step: a host returning neither `:ok` nor
      # `{:error, reason}` is failed closed with a 403. Named separately because "the authorize
      # 403" reads like one site and is two.
      port = listen(authorize: fn _conn -> :yes_please end)

      {bytes, state} = exchange(port, unfinished("POST"), 1)

      assert String.contains?(bytes, "HTTP/1.1 403")
      assert closes?(bytes)
      assert state == :closed
    end

    test "a 405 ends the connection instead of draining the body it refused" do
      # A PUT WITH A BODY, not a GET. A GET leaves nothing unread, so it would pass whether or
      # not the header is sent and would pin nothing. The method check refuses every non-POST,
      # and a non-POST is free to carry a body.
      port = listen([])

      {bytes, state} = exchange(port, unfinished("PUT"), 1)

      assert String.contains?(bytes, "HTTP/1.1 405")
      assert String.downcase(bytes) =~ "allow: post"
      assert closes?(bytes)
      assert state == :closed
    end

    test "a 415 ends the connection instead of draining the body it refused" do
      # The two sites 1.0.2 added in front of the body read: a body marked with a coding, and
      # a second Content-Type line (the helper writes the first). Each inherits the close from
      # the step it was added to; pinned here, on a socket, so that stays true.
      for headers <- [[{"content-encoding", "gzip"}], [{"content-type", "text/plain"}]] do
        port = listen([])

        {bytes, state} = exchange(port, unfinished("POST", headers), 1)

        assert String.contains?(bytes, "HTTP/1.1 415")
        assert closes?(bytes)
        assert state == :closed
      end
    end

    test "a refusal over the adapter's drain cap now announces the close it always did" do
      # THE CASE WHERE THE CLIENT WAS TOLD NOTHING. Above bandit's 8_000_000-byte drain cap the
      # drain fails, the adapter logs `Unable to read remaining data in request body` and drops
      # the connection -- pipelined request lost, no `connection: close` in the response that
      # preceded it. Measured before the fix in
      # slice 003's record `probe-d-bandit-drain-limits.txt` (internal):
      #
      #     authorize 403, 9000160-byte body   responses=1  socket=closed
      #
      # The connection ended either way. What changes is that the client is now told.
      port = listen(authorize: fn _conn -> {:error, :nope} end)

      big = call_json(1, @over_drain_cap)

      {bytes, state} = exchange(port, req("POST", big) <> good_post(2), 1)

      assert String.contains?(bytes, "HTTP/1.1 403")
      assert closes?(bytes)
      assert state == :closed
      # Stated so nobody reads a promise into the fix: the second request is still not
      # answered, and it cannot be. Reading the body of a caller already refused is the thing
      # being declined.
      assert responses(bytes) == 1
    end

    test "an oversized body still ends the connection and says so" do
      # The 413 is the site that was already correct, and it is pinned here rather than
      # assumed: it moved from its own `close_after/1` call to the one path all six now share,
      # and a refactor that drops a behaviour while centralising it is exactly the shape this
      # repository keeps finding. Over @max_body_bytes (1_048_576) but under the adapter's
      # drain cap, so this is the transport's own refusal and not the adapter's.
      port = listen([])

      big = call_json(1, 1_100_000)

      {bytes, state} = exchange(port, req("POST", big) <> good_post(2), 1)

      assert String.contains?(bytes, "HTTP/1.1 413")
      assert closes?(bytes)
      assert state == :closed
    end
  end

  describe "the harness itself: what it will and will not report as a measurement" do
    test "a response split across the hold window is read whole, not cut at it" do
      # THE ANCHOR FOR THE COMPLETENESS CHANGE. `drain/2` ended the read on @quiet_ms of
      # silence, so a response whose body lagged its headers by longer than that came back
      # TRUNCATED and the connection came back `:open` -- a verdict, from a partial buffer.
      # Completeness now comes from `content-length`, so the gap is irrelevant.
      body = String.duplicate("z", 4_000)
      head = "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n\r\n"

      port =
        fake_listener(fn sock ->
          :gen_tcp.send(sock, head)
          Process.sleep(@hold_ms * 2)
          :gen_tcp.send(sock, body)
          :gen_tcp.close(sock)
        end)

      {bytes, state} = exchange(port, "GET / HTTP/1.1\r\nhost: x\r\n\r\n", 1)

      assert byte_size(bytes) == byte_size(head) + byte_size(body)
      assert state == :closed
    end

    test "an aborted connection is repeated, and the repeat is announced" do
      # THE POSITIVE ANCHOR FOR THE REPEAT, and it exists because round 1 lane m showed the old
      # one was CONTAINED: it interpolated #{@attempts} into its own expected message, so the
      # constant sat on both sides and could not disagree with itself. Setting @attempts to 1 --
      # deleting the repeat outright -- left the whole suite green.
      #
      # This one fails if the repeat is removed, because the first exchange is aborted and only
      # a repeat can reach the answer. SO_LINGER 0 makes close/1 send an RST rather than a FIN,
      # which is the real listener's behaviour when it closes with a body still unread.
      body = String.duplicate("z", 64)
      head = "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n\r\n"
      seen = :counters.new(1, [])

      port =
        fake_listener(fn sock ->
          # Read first, so the abort is ordered AFTER the request rather than racing it.
          _ = :gen_tcp.recv(sock, 0, 2_000)

          if :counters.get(seen, 1) == 0 do
            :counters.add(seen, 1, 1)
            :inet.setopts(sock, [{:linger, {true, 0}}])
          else
            :gen_tcp.send(sock, head <> body)
          end

          :gen_tcp.close(sock)
        end)

      announced =
        capture_io(:stderr, fn ->
          send(self(), {:exchanged, exchange(port, "GET / HTTP/1.1\r\nhost: x\r\n\r\n", 1)})
        end)

      assert_received {:exchanged, {bytes, state}}
      assert byte_size(bytes) == byte_size(head) + byte_size(body)
      assert state == :closed
      assert announced =~ "produced no measurement"
    end

    test "a server that closes without answering is reported at once, and is NOT repeated" do
      # ROUND 1 LANE m's ATTACK, kept as a test. A listener silent on the first four connections
      # and answering on the fifth used to PASS: the repeat walked past four refusals to reach an
      # answer, which is laundering an intermittently broken server rather than measuring it.
      # A clean close is now a measurement and stops the exchange dead.
      seen = :counters.new(1, [])

      port =
        fake_listener(fn sock ->
          _ = :gen_tcp.recv(sock, 0, 2_000)
          :counters.add(seen, 1, 1)

          if :counters.get(seen, 1) > 4 do
            body = "{}"
            :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n" <> body)
          end

          :gen_tcp.close(sock)
        end)

      announced =
        capture_io(:stderr, fn ->
          assert_raise RuntimeError, ~r/closed the connection without answering/, fn ->
            exchange(port, "GET / HTTP/1.1\r\nhost: x\r\n\r\n", 1)
          end
        end)

      # The absence of a repeat is the whole assertion: one silence, one report.
      refute announced =~ "produced no measurement"
      assert :counters.get(seen, 1) == 1
    end

    test "a connection aborted every time raises after the bound instead of looping" do
      # The bound is written as a LITERAL here. @attempts appears on the other side of this
      # comparison only, so raising or lowering it breaks this test instead of moving with it.
      port =
        fake_listener(fn sock ->
          _ = :gen_tcp.recv(sock, 0, 2_000)
          :inet.setopts(sock, [{:linger, {true, 0}}])
          :gen_tcp.close(sock)
        end)

      capture_io(:stderr, fn ->
        assert_raise RuntimeError,
                     ~r/^5 exchange\(s\) in a row were aborted/,
                     fn -> exchange(port, "GET / HTTP/1.1\r\nhost: x\r\n\r\n", 1) end
      end)
    end
  end

  describe "the body read timeout is the Plug's option, stated, and it is what bounds a drip client" do
    # `Plug.Test` cannot time out (its read_body is a binary part), so this is the one place the
    # deadline is measured: a real Bandit listener, a client that sends its headers and a tenth
    # of its declared body and then nothing. The server's answer is 408, and WHEN it comes is
    # the option -- measured at two values so the number is the option's and not the adapter's
    # default (15,000 ms, which nobody had chosen for two releases).
    defp drip(port, declared, sent, wait_ms) do
      {:ok, sock} =
        :gen_tcp.connect(
          ~c"127.0.0.1",
          port,
          [:binary, active: false, packet: :raw],
          @connect_ms
        )

      head = req("POST", "", declared: declared)
      :ok = :gen_tcp.send(sock, head <> sent)
      {us, result} = :timer.tc(fn -> :gen_tcp.recv(sock, 0, wait_ms) end)
      :gen_tcp.close(sock)
      {div(us, 1000), result}
    end

    test "init/1 takes read_timeout: and refuses a value that is not a positive integer" do
      assert %{read_timeout: 250} =
               HTTP.init(
                 catalog: Catalog,
                 dispatch: fn _n, a, _o -> {:ok, a} end,
                 authorize: fn _conn -> :ok end,
                 allowed_origins: :any,
                 read_timeout: 250
               )

      for bad <- [0, -1, 1.5, "250", :infinity, nil] do
        assert_raise ArgumentError, ~r/read_timeout/, fn ->
          HTTP.init(
            catalog: Catalog,
            dispatch: fn _n, a, _o -> {:ok, a} end,
            authorize: fn _conn -> :ok end,
            allowed_origins: :any,
            read_timeout: bad
          )
        end
      end
    end

    test "init/1 takes connection_timeout: and refuses a value that is not a positive integer" do
      assert %{connection_timeout: 900} =
               HTTP.init(
                 catalog: Catalog,
                 dispatch: fn _n, a, _o -> {:ok, a} end,
                 authorize: fn _conn -> :ok end,
                 allowed_origins: :any,
                 connection_timeout: 900
               )

      # The default is twice read_timeout, derived from whatever read_timeout is set to.
      assert %{connection_timeout: 500, read_timeout: 250} =
               HTTP.init(
                 catalog: Catalog,
                 dispatch: fn _n, a, _o -> {:ok, a} end,
                 authorize: fn _conn -> :ok end,
                 allowed_origins: :any,
                 read_timeout: 250
               )

      default =
        HTTP.init(
          catalog: Catalog,
          dispatch: fn _n, a, _o -> {:ok, a} end,
          authorize: fn _conn -> :ok end,
          allowed_origins: :any
        )

      assert default.connection_timeout == 2 * HTTP.read_timeout_default()
      assert HTTP.connection_timeout_factor() == 2

      for bad <- [0, -1, 1.5, "900", :infinity, nil] do
        assert_raise ArgumentError, ~r/connection_timeout/, fn ->
          HTTP.init(
            catalog: Catalog,
            dispatch: fn _n, a, _o -> {:ok, a} end,
            authorize: fn _conn -> :ok end,
            allowed_origins: :any,
            connection_timeout: bad
          )
        end
      end
    end

    test "a drip client is answered 408 at the deadline set, at two values" do
      body = call_json(1, 200)
      partial = binary_part(body, 0, 20)

      {ms_short, {:ok, bytes_short}} =
        drip(listen(read_timeout: 300), byte_size(body), partial, 5_000)

      assert bytes_short =~ "HTTP/1.1 408"
      # This package's refusal, not the adapter's bare 408: the JSON-RPC error object every
      # refusal carries, and the connection closed as for every refusal before the body is read.
      assert bytes_short =~ "connection: close"
      assert bytes_short =~ ~s("code":-32600)
      assert bytes_short =~ "not received within 300 ms"

      assert ms_short >= 300 and ms_short < 1_500,
             "408 came at #{ms_short} ms for a 300 ms deadline"

      {ms_long, {:ok, bytes_long}} =
        drip(listen(read_timeout: 1_500), byte_size(body), partial, 5_000)

      assert bytes_long =~ "HTTP/1.1 408"

      assert ms_long >= 1_500 and ms_long < 3_000,
             "408 came at #{ms_long} ms for a 1,500 ms deadline"
    end

    test "a chunked body is refused with 411 before it is read, so no drip can reset the deadline chunk by chunk" do
      # The adapter reads a chunked body chunk by chunk, each chunk on its own clock, and gathers
      # chunks until the length asked for is filled: a client sending one byte per chunk was
      # SERVED after 43 s under a 15 s deadline (a review lane's measurement). An MCP request is
      # one complete JSON message under a 1 MiB cap; it declares its length or it is refused.
      port = listen(read_timeout: 300)

      {:ok, sock} =
        :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], @connect_ms)

      head =
        "POST /mcp HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/json\r\n" <>
          "transfer-encoding: chunked\r\nmcp-protocol-version: #{@modern}\r\n" <>
          "mcp-method: tools/call\r\nmcp-name: echo\r\n\r\n"

      started = System.monotonic_time(:millisecond)
      :ok = :gen_tcp.send(sock, head)
      {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
      elapsed = System.monotonic_time(:millisecond) - started
      :gen_tcp.close(sock)
      assert bytes =~ "HTTP/1.1 411"
      assert bytes =~ "connection: close"
      assert bytes =~ "must declare its length"
      assert elapsed < 300, "the 411 came at #{elapsed} ms; it is issued before the body is read"
    end

    test "a body over the adapter's read length and under the cap is one deadline, not two" do
      # The transport reads the body in 65,536-byte pieces, each read given what remains of ONE
      # deadline. Under a per-read clock a client that completes a piece just before the deadline
      # buys a fresh one for the next piece (measured before this: 1,909 ms for 1,000). A
      # partial arrival does not reset a socket read's clock, so the sends land exactly on the
      # piece boundaries: fourteen pieces at once, the fifteenth at 800 ms, then nothing (the
      # sixteenth never comes).
      piece = 65_536
      body = call_json(1, 1_048_576 - byte_size(call_json(1, 0)))
      assert byte_size(body) == 1_048_576
      port = listen(read_timeout: 1_000)

      {:ok, sock} =
        :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], @connect_ms)

      started = System.monotonic_time(:millisecond)
      :ok = :gen_tcp.send(sock, req("POST", "", declared: byte_size(body)))
      Process.sleep(100)
      :ok = :gen_tcp.send(sock, binary_part(body, 0, piece * 14))
      Process.sleep(700)
      :ok = :gen_tcp.send(sock, binary_part(body, piece * 14, piece))
      result = :gen_tcp.recv(sock, 0, 5_000)
      elapsed = System.monotonic_time(:millisecond) - started
      :gen_tcp.close(sock)
      assert {:ok, bytes} = result
      assert bytes =~ "HTTP/1.1 408"

      assert elapsed >= 1_000 and elapsed < 1_600,
             "408 came at #{elapsed} ms for a 1,000 ms deadline"
    end

    # HTTP/2, which Bandit serves on the same plaintext listener by prior knowledge. Its body
    # reader gathers DATA frames inside one read_body/2 call, each frame on its own clock, so a
    # review lane dripping one byte per frame was SERVED after 20 s under a 300 ms deadline.
    defp h2_headers(body_length) do
      [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "localhost"},
        {":path", "/mcp"},
        {"content-type", "application/json"},
        {"content-length", Integer.to_string(body_length)},
        {"mcp-protocol-version", @modern},
        {"mcp-method", "tools/call"},
        {"mcp-name", "echo"}
      ]
    end

    # Sends `frames` on the stream `interval` ms apart from another process, so the test
    # process can read the response as it arrives and time THAT: a first cut timed its own
    # send loop, which measured nothing about the server (a review lane's finding).
    defp drip_h2(sock, frames, interval) do
      spawn(fn ->
        for send <- frames do
          Process.sleep(interval)
          send.(sock)
        end
      end)
    end

    defp h2_answered_at(sock, started) do
      result = BeamMCP.H2C.response(sock, 5_000)
      elapsed = System.monotonic_time(:millisecond) - started
      BeamMCP.H2C.close(sock)
      {result, elapsed}
    end

    test "over HTTP/2 a drip of one byte per frame is still answered at the deadline, and the refusal is readable" do
      body = call_json(1, 200)
      port = listen(read_timeout: 300)
      started = System.monotonic_time(:millisecond)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

      # Twenty frames over two seconds: a per-frame clock never fires while they keep coming,
      # and a whole-body clock answers at 300 ms regardless.
      frames = for i <- 0..19, do: &BeamMCP.H2C.data(&1, binary_part(body, i, 1))
      drip_h2(sock, frames, 100)
      {result, elapsed} = h2_answered_at(sock, started)

      # The client applies RFC 9113, 8.2.2 to the response as nghttp2 does: a `connection`
      # header here would be `{:malformed, "connection"}`, the reset a lane's Node client saw.
      assert {:ok, headers, response_body} = result
      assert {":status", "408"} in headers
      assert response_body =~ "not received within 300 ms"

      assert elapsed >= 300 and elapsed < 1_000,
             "the answer came at #{elapsed} ms for a 300 ms deadline"
    end

    # The connection watchdog of a stream whose client hung up mid-read. The stream is killed
    # with its connection, so its `after` never disarms the watchdog; before the watchdog
    # monitored its stream, each one lived on to the connection deadline (30 s by default),
    # one per such stream, outside every limit the host sets (a review lane).
    test "over HTTP/2 a client that closes mid-read leaves no connection watchdog behind" do
      body = call_json(1, 200)
      port = listen(read_timeout: 10_000, connection_timeout: 10_000)
      watchdogs = fn -> Enum.count(Process.list(), &watchdog?/1) end
      before = watchdogs.()

      socks =
        for _ <- 1..5 do
          sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))
          sock
        end

      # The reads are waiting on bodies that never come: one watchdog per stream.
      assert Enum.any?(1..50, fn _ ->
               Process.sleep(20)
               watchdogs.() >= before + 5
             end)

      Enum.each(socks, &BeamMCP.H2C.close/1)

      assert Enum.any?(1..50, fn _ ->
               Process.sleep(20)
               watchdogs.() == before
             end),
             "#{watchdogs.() - before} connection watchdog(s) outlived their streams"
    end

    defp watchdog?(pid) do
      match?(
        {:current_function, {BeamMCP.Transport.HTTP, :watch_connection, _}},
        Process.info(pid, :current_function)
      )
    end

    test "over HTTP/2 an empty DATA frame returns to the deadline's clock like any other" do
      # The adapter's reader returns when the frames gathered EXCEED the length asked for; an
      # empty frame exceeds nothing, so under a length of zero a drip of empty frames held
      # the read (2,321 ms for 300 in this slice's red; a review lane measured 2,021) and grew
      # its accumulator by one empty binary per frame. The length asked for is now below zero.
      body = call_json(1, 200)
      port = listen(read_timeout: 300)
      started = System.monotonic_time(:millisecond)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

      frames = List.duplicate(&BeamMCP.H2C.data(&1, <<>>), 20)
      drip_h2(sock, frames, 100)
      {result, elapsed} = h2_answered_at(sock, started)

      assert {:ok, headers, _body} = result
      assert {":status", "408"} in headers

      assert elapsed >= 300 and elapsed < 1_000,
             "the answer came at #{elapsed} ms for a 300 ms deadline"
    end

    test "over HTTP/2 a HEADERS frame without END_STREAM in the middle of a body is reset by the adapter as malformed, not answered as our fault" do
      # Until Bandit 1.13 this was the other control-frame hold: the adapter read a HEADERS
      # without END_STREAM as trailers, ignored it with a warning and waited again, and this
      # test pinned the hold so that it would fail the day Bandit bounded it. That day came
      # (Bandit #682): RFC 9113 8.1 makes such a frame a malformed request, and the adapter now
      # raises its own stream error out of `read_body`. Measured on 1.13.1 against the previous
      # transport: the client got 500 / -32603 "Internal error", because `call/2`'s rescue took
      # the adapter's signal for a fault of ours. The adapter's error is the adapter's to answer:
      # a stream reset, PROTOCOL_ERROR, at the frame, not a JSON-RPC envelope at the deadline.
      body = call_json(1, 200)
      port = listen(read_timeout: 300, connection_timeout: 30_000)
      started = System.monotonic_time(:millisecond)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

      frames =
        List.duplicate(&BeamMCP.H2C.headers(&1, [{"x-lane", "b"}]), 10) ++
          [&BeamMCP.H2C.data(&1, body, true)]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          drip_h2(sock, frames, 100)
          {result, elapsed} = h2_answered_at(sock, started)
          assert {:rst, 0x1} = result
          # The first offending frame goes out at about 100 ms; the read deadline is 300.
          assert elapsed < 300, "the stream ended at #{elapsed} ms, not at the first bad frame"
        end)

      # Nothing of ours answered it: no -32603 line from this transport's fault path.
      refute log =~ "beam_mcp", "the transport logged the adapter's error as its own: " <> log
    end

    test "over HTTP/2 a body is refused at the frame that crosses the cap, not at the stream's end" do
      # The size rule on a `:more` piece is HTTP/2's alone -- over HTTP/1 a read never asks
      # past the cap -- and it decides WHEN the 413 comes: at the crossing frame, not after
      # the stream ends or the deadline lapses. A mutant that gave it a piece of slack held a
      # 64 KiB overrun in memory and answered a stream still open with 408 at the deadline.
      #
      # This client writes every frame without reading the server's WINDOW_UPDATEs, so the
      # listener advertises a stream window that covers the whole body. Bandit 1.14 enforces
      # the stream window it advertises (GHSA-c3g7-2pg5-qvwh); at its default of 65,535 bytes
      # this burst is a flow-control violation, reset with FLOW_CONTROL_ERROR before the cap is
      # reached (measured on 1.15.0). The window here covers the burst so that the cap is
      # what refuses it. It is not advice: what the adapter queues for a stream is bounded by
      # this window, so a larger one lets one stream put more in memory before the 413 (the
      # README has the measurement).
      cap = 1_048_576
      frame = :binary.copy(<<"x">>, 16_384)

      port =
        listen([read_timeout: 300],
          http_2_options: [default_local_settings: [initial_window_size: 2 * cap]]
        )

      sock = BeamMCP.H2C.open(port, h2_headers(cap + 3 * byte_size(frame)))

      # Sixty-four frames reach the cap exactly; the sixty-fifth crosses it. Two more are
      # sent so the crossing is not the last frame, and the stream is never ended.
      for _ <- 1..66, do: BeamMCP.H2C.data(sock, frame)
      result = BeamMCP.H2C.response(sock, 5_000)
      BeamMCP.H2C.close(sock)

      assert {:ok, headers, body} = result
      assert {":status", "413"} in headers
      assert body =~ "Request body exceeds #{cap} bytes"
    end

    # Until Bandit 1.14 a WINDOW_UPDATE re-armed the adapter's own per-read wait, which nothing
    # outside it could end: a stream fed one every 100 ms was held past a 300 ms deadline until
    # its body came (at least 1,000 ms for ten frames), the residue the threat model stated, and
    # a test pinned it so it
    # would fail the day the adapter bounded it. That day came: 1.14.0 fixed control frames
    # resetting the body read timeout (GHSA-p2qv-vx88-385x), and on 1.15.0 every control frame
    # a client can send while a body is owed was measured answered at the deadline (slice 060's
    # probe: 301-329 ms). These now pin the bound, each frame kind on its own, so a release of
    # the adapter that re-arms its wait on any of them fails here.
    for {kind, filler} <- [
          {"a stream WINDOW_UPDATE", quote(do: &BeamMCP.H2C.window_update(&1, 1))},
          {"a connection WINDOW_UPDATE", quote(do: &BeamMCP.H2C.window_update(&1, 1, 0))},
          {"a PING", quote(do: &BeamMCP.H2C.ping/1)},
          {"an empty SETTINGS", quote(do: &BeamMCP.H2C.settings/1)},
          {"a PRIORITY", quote(do: &BeamMCP.H2C.priority/1)}
        ] do
      test "over HTTP/2 #{kind} every 100 ms does not hold a body read: the 408 comes at the deadline" do
        body = call_json(1, 200)
        # High connection deadline: this is the adapter's per-stream read, not the watchdog.
        port = listen(read_timeout: 300, connection_timeout: 30_000)
        started = System.monotonic_time(:millisecond)
        sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

        frames = List.duplicate(unquote(filler), 10) ++ [&BeamMCP.H2C.data(&1, body, true)]
        drip_h2(sock, frames, 100)
        {result, elapsed} = h2_answered_at(sock, started)

        assert {:ok, headers, _body} = result
        assert {":status", "408"} in headers

        assert elapsed >= 300 and elapsed < 1_000,
               "the answer came at #{elapsed} ms for a 300 ms deadline: the adapter holds the read again"
      end
    end

    # Sends `filler` on `stream` every 100 ms for `ms` from another process; the connection is
    # never fed a body byte, so nothing this package's read loop can end brings the stream back.
    defp pin_stream(sock, stream, filler, ms) do
      spawn(fn ->
        for _ <- 1..div(ms, 100) do
          Process.sleep(100)
          filler.(sock, stream)
        end
      end)
    end

    # THE WATCHDOG, ON THE PATH STILL REACHABLE. It was built for the hold above (029b): a
    # stream's read could not be ended from outside the adapter, but its connection could. On
    # Bandit 1.14 and later no client behaviour measured holds a read past `read_timeout`, so
    # at the default (`connection_timeout` twice `read_timeout`) the read ends first and the
    # watchdog stands down. It stays as a backstop against an adapter that holds a read again,
    # and it is reached whenever a host sets `connection_timeout` below `read_timeout`: a body
    # read still waiting at the connection deadline closes its connection. These tests drive it
    # that way, with a client that owes its body and sends nothing (WINDOW_UPDATE frames do not
    # change what is measured; they no longer hold anything).
    test "over HTTP/2 a body read still waiting at the connection deadline closes its connection with a readable GOAWAY" do
      # read_timeout 1000, connection_timeout 600, nothing else in flight: the whole connection
      # is closed at 600 -- a GOAWAY the client can read, not a reset -- before the stream's
      # own 408 would have come at 1000.
      body = call_json(1, 200)
      port = listen(read_timeout: 1_000, connection_timeout: 600)
      started = System.monotonic_time(:millisecond)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

      result = BeamMCP.H2C.response(sock, 5_000)
      elapsed = System.monotonic_time(:millisecond) - started
      BeamMCP.H2C.close(sock)

      assert {:goaway, 0, _last} = result

      assert elapsed >= 600 and elapsed < 1_000,
             "the connection closed at #{elapsed} ms for a 600 ms connection deadline"
    end

    test "over HTTP/2 HEADERS frames without END_STREAM no longer pin a connection: the stream is reset and the connection still serves" do
      # The connection-level twin of the test above. It used to close the pinned connection
      # with a GOAWAY at the connection deadline (029b's watchdog). On Bandit 1.13 the first
      # such frame ends the stream, so there is nothing left to pin: the stream is reset at
      # once, and a second request on the same connection is served normally.
      body = call_json(1, 200)
      port = listen(read_timeout: 300, connection_timeout: 600)
      started = System.monotonic_time(:millisecond)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))
      pin_stream(sock, 1, fn s, st -> BeamMCP.H2C.headers(s, [{"x-fill", "y"}], st) end, 300)

      result = BeamMCP.H2C.response(sock, 5_000)
      elapsed = System.monotonic_time(:millisecond) - started
      assert {:rst, 0x1} = result
      assert elapsed < 600, "the stream ended at #{elapsed} ms, at the connection deadline"

      second = call_json(2)
      :ok = BeamMCP.H2C.request(sock, 3, h2_headers(byte_size(second)))
      :ok = BeamMCP.H2C.data(sock, second, true, 3)
      assert {:ok, headers, _body} = BeamMCP.H2C.response(sock, 5_000, 3)
      assert {":status", "200"} in headers
      BeamMCP.H2C.close(sock)
    end

    test "over HTTP/2 the connection is not closed while another stream on it is still within its own deadline" do
      # A read waiting past its connection deadline does not close the connection out from
      # under a sibling still within its deadline: the watchdog waits for the latest live
      # deadline, not the first. Stream 1 is armed at t~0 (deadline 600); stream 3 opens ~400
      # ms later (deadline ~1000). The connection is closed at ~1000, not 600 -- without the
      # wait it would close at 600 and cut stream 3 off. read_timeout 3000, so neither stream's
      # own 408 comes first.
      body = call_json(1, 200)
      port = listen(read_timeout: 3_000, connection_timeout: 600)
      started = System.monotonic_time(:millisecond)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

      Process.sleep(400)
      BeamMCP.H2C.request(sock, 3, h2_headers(byte_size(body)))

      assert {:goaway, 0, _last} = BeamMCP.H2C.response(sock, 5_000, 1)
      elapsed = System.monotonic_time(:millisecond) - started
      BeamMCP.H2C.close(sock)

      assert elapsed >= 1_000 and elapsed < 2_000,
             "the connection closed at #{elapsed} ms; stream 3's deadline (~1000 ms) should hold it"
    end

    test "over HTTP/2 a legitimate stream on the pinned connection is served before the close, and the close is a GOAWAY not a reset" do
      # The cost, stated on the row and measured here: the legitimate stream that already
      # answered is fine; a stream still open when the close fires dies with the connection.
      body = call_json(1, 0)
      port = listen(read_timeout: 3_000, connection_timeout: 600)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))

      # Stream 3: a complete body at once. Answered 200 before the close.
      BeamMCP.H2C.request(sock, 3, h2_headers(byte_size(body)))
      BeamMCP.H2C.data(sock, body, true, 3)
      assert {:ok, legit_headers, _} = BeamMCP.H2C.response(sock, 5_000, 3)
      assert {":status", "200"} in legit_headers

      # Stream 1: its body still owed at the connection deadline (600, under the 3000 read).
      assert {:goaway, 0, _last} = BeamMCP.H2C.response(sock, 5_000, 1)
      BeamMCP.H2C.close(sock)
    end

    test "over HTTP/2 a whole body under the deadline is served, and a refusal before the body is a response, not a stream reset" do
      body = call_json(1, 0)
      port = listen(read_timeout: 1_000)
      sock = BeamMCP.H2C.open(port, h2_headers(byte_size(body)))
      BeamMCP.H2C.data(sock, body, true)
      assert {:ok, headers, response_body} = BeamMCP.H2C.response(sock, 5_000)
      assert {":status", "200"} in headers
      assert response_body =~ ~s("id":1)
      BeamMCP.H2C.close(sock)

      # An Origin refusal is issued before the body: over HTTP/1.1 it carries connection: close;
      # over HTTP/2 that header is a malformed response (RFC 9113, 8.2.2) and the client saw a
      # stream reset instead of the 403.
      port = listen(allowed_origins: ["https://app.example.com"])

      # Pseudo-headers first: a regular header ahead of them is the client's protocol error.
      sock =
        BeamMCP.H2C.open(
          port,
          h2_headers(byte_size(body)) ++ [{"origin", "https://evil.example"}]
        )

      assert {:ok, headers, refusal} = BeamMCP.H2C.response(sock, 5_000)
      assert {":status", "403"} in headers
      assert refusal =~ "Origin not allowed"
      BeamMCP.H2C.close(sock)
    end

    test "the default is the stated one, and a drip client under it is not answered inside a second" do
      assert HTTP.read_timeout_default() == 15_000
      # The moduledoc's entry renders the constant, not a literal beside it.
      {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} = Code.fetch_docs(HTTP)
      assert moduledoc =~ "default `#{HTTP.read_timeout_default()}`"
      body = call_json(1, 200)
      {_ms, result} = drip(listen([]), byte_size(body), binary_part(body, 0, 20), 1_000)
      assert result == {:error, :timeout}
    end
  end

  describe "an error the adapter raises while this transport answers is the adapter's" do
    test "over HTTP/1.1 a client that resets the socket before the answer leaves no fault line of ours" do
      # The send half of the rule, on a real listener (a review lane's probe, made a test).
      # The dispatch takes 300 ms; the client sends its request and resets the socket (linger
      # 0) at 50 ms, so the answer meets a closed socket and the adapter raises its own
      # transport error out of `send_resp`. Before, that error went through the host-fault
      # branch and then this transport's fault branch: two error lines blaming the host's code
      # and this package for the adapter's state. Now it is handed back; the adapter decides
      # what to log (Bandit logs client closures only under its `log_client_closures`).
      port =
        listen(
          dispatch: fn _n, a, _o ->
            Process.sleep(300)
            {:ok, a}
          end
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, sock} =
            :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, linger: {true, 0}])

          :ok = :gen_tcp.send(sock, good_post(1))
          Process.sleep(50)
          :gen_tcp.close(sock)
          Process.sleep(800)
        end)

      refute log =~ "beam_mcp", "the adapter's send error was logged as ours: " <> log
      refute log =~ "Internal error"
    end
  end
end
