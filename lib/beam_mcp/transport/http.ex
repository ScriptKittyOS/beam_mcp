# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

# `plug` and `bandit` are optional dependencies, and `optional: true` governs dependency
# RESOLUTION, not compilation. Without this guard, `import Plug.Conn` is a hard compile error
# for every consumer that does not have Plug -- which is every stdio-only host, i.e. every
# 0.2.0 consumer upgrading. A lane caught it by building the package with the optional deps
# removed: the package did not compile at all, while the README and CHANGELOG inside the
# tarball claimed it would.
if Code.ensure_loaded?(Plug) do
  defmodule BeamMCP.Transport.HTTP do
    # THE BODY READ DEADLINE, A CHOSEN NUMBER. `read_body/2`'s `:read_timeout` is a whole-body
    # deadline: a client that has sent its headers and then drips the body is answered 408 when
    # it lapses, however many bytes arrived. For two releases this package passed none and the
    # value in force was Bandit's default for such a call -- 15,000 ms -- which the README
    # called "inherited from the server". It was not a server setting and nobody had chosen
    # it (a review lane read Bandit and ThousandIsland and found no knob). The number is kept,
    # and it is now chosen. What 15 s means is arithmetic, not a link measurement (every
    # measurement this package has is on loopback): a body at the 1,048,576-byte cap under a
    # 15,000 ms whole-body deadline needs 68.3 KiB/s (69.9 kB/s, ~559 kbit/s) sustained, below which a
    # legitimate maximum-size request is answered 408; and a drip attack costs the host at most
    # the body cap per connection for fifteen seconds -- a legitimate request was served in
    # under 0.01 s while 12,000 drip connections had been opened against it (2026-09-07;
    # cumulative opens with attrition under way, not a steady state). It is a DoS control, and
    # the host's: a host behind a slow link raises it, a host facing the open internet lowers
    # it, through `read_timeout:`. `Plug.Test` never times out, so the deadline is measured
    # against a real listener (`http_bandit_test.exs`).
    @read_timeout_default 15_000
    @connection_timeout_factor 2

    @moduledoc """
    Stateless Streamable HTTP transport: a `Plug` serving `2026-07-28` at one endpoint.

    A second caller of `BeamMCP.Server.handle_message/2`, which this module does not change.
    Every request stands alone: **no sessions, no `Mcp-Session-Id`, no SSE resumability**,
    all three removed from the transport in `2026-07-28`.

    Available only when `plug` is present. `plug` and `bandit` are optional dependencies, so a
    stdio-only host does not pull an HTTP server into its tree and this module simply does not
    exist there.

    ## Two options with no defaults, and why

    The package cannot decide who may call it: it has no view of a host's identity model, and
    deciding on the host's behalf would be claiming something it cannot keep. But a Plug that
    serves `tools/call` to anyone who can reach the port is a confused-deputy surface, and
    "the host should have authenticated" is documentation rather than a control.

    So both decisions are **required options with no defaults**. A host that omits either gets
    an `ArgumentError` when the Plug is initialised:

      * `:authorize`: `(Plug.Conn.t() -> :ok | {:error, term()})`, called before any message
        is handled. Whatever it returns as a reason goes to the log, never to the caller.
        It runs before the body is read, so it decides on headers. `Mcp-Name` and
        `Mcp-Param-{Name}` may arrive Base64-encoded (`=?base64?...?=`), and this module
        accepts either form; the conn handed to this hook, and to `:authorize_body`, carries
        each of them in one spelling, however the client sent it: plain when the value can
        be a plain header value (printable ASCII, no space at either end, not shaped like the
        encoding), encoded when it cannot. A rule on a tool's name written as
        `get_req_header(conn, "mcp-name") == ["wipe"]` therefore holds however the client
        spelled it. A rule on a value outside that set compares with its encoding, or decodes
        it. An integer parameter has one header spelling, the integer's decimal string: a
        request that spells it another way (`42.0`) is refused once its body is read, so for
        every request that is served this hook read the decimal. Each `Mcp-*` header is one
        line of UTF-8: a request that repeats one, or sends one that is not UTF-8 as it was
        sent or once its encoded form is decoded, is refused before this hook runs, so
        `Plug.Conn.get_req_header/2` returns a list of one or none, and what it holds is text. A hook that verifies a signature over these headers verifies
        the one spelling, not the bytes a client that encoded without need sent.
      * `:allowed_origins`: `[String.t()]` or `:any`. The specification makes validating
        `Origin` a MUST, to prevent DNS rebinding; which origins are legitimate is host
        knowledge. `:any` must be chosen explicitly.

    A required argument with no default is a contract, because a host cannot start without
    answering it.

    ## One optional option: `:authorize_body`

    The `:authorize` hook runs **before** the body is read, which is what lets it refuse an
    unauthenticated caller without buffering megabytes on their behalf. The cost of that
    position is that it cannot see the body, so body-signature authentication (HMAC over the
    payload, an asymmetric signature) is not merely awkward through it but structurally
    impossible: there is no argument through which the bytes arrive.

      * `:authorize_body`: `(Plug.Conn.t(), binary() -> :ok | {:error, term()})`, optional,
        called **after** the body is read and **before** it is decoded. The second argument is
        the request body exactly as received. Whatever it returns as a reason goes to the log,
        never to the caller.
      * `:read_timeout`: positive integer, milliseconds, default `#{@read_timeout_default}`. One whole-body
        deadline, this package's own: the body is read in pieces against one clock, each read
        given what remains, so a client that has sent its headers and then drips the body is
        answered `408` when it lapses, however many bytes arrived and however the adapter splits
        the reads (over HTTP/2 the adapter's reader is asked for less than one frame, so every
        DATA frame, an empty one included, returns to this clock; a control frame does not hold
        the read: on `Bandit` 1.15, this package's floor, a stream fed WINDOW_UPDATE, PING,
        SETTINGS or PRIORITY frames while its body is owed is answered `408` at the deadline,
        where before 1.14 a WINDOW_UPDATE re-armed the adapter's own wait and held the stream
        past it. An exception the adapter raises (a HEADERS without END_STREAM in the middle of
        a body, a malformed request) is handed back to the adapter, which resets the stream; it
        is not answered as `-32603`. The adapter caps the streams per connection itself, 500 by
        default, set with `http_2_options: [default_local_settings: [max_concurrent_streams: n]]`;
        `http_2_options: [enabled: false]` removes HTTP/2 from the listener). A body must declare its
        length; `transfer-encoding: chunked` is refused with `411` before the read, since a
        chunked body is read chunk by chunk on a per-chunk clock that no deadline above it can
        bound. The body is read as UTF-8 JSON and as nothing else: a `Content-Type` that is
        not `application/json` (alone or with `charset=utf-8`) and any `Content-Encoding` but
        `identity` are refused with `415` before the read, and so is a request with no
        `Content-Type` unless `:allow_missing_content_type` is set (below). The `408` is this Plug's
        JSON-RPC refusal, with `connection: close` over HTTP/1.1 (over HTTP/2 the stream ends
        with the response); nothing is written to the host's log for it: the adapter's own
        error-level line at its read timeout no longer fires, since the deadline is this Plug's.
      * `:connection_timeout`: positive integer, milliseconds, default twice `:read_timeout`.
        The whole-body deadline above is a stream's; this one is the stream's **connection**'s,
        over HTTP/2. When a body read has been waiting this long and nothing else on the
        connection is still within its own body deadline, the connection is closed with a
        `GOAWAY` the client can read (an OTP `GenServer.stop` on the socket handler, not a
        forged adapter message or a reset). It was built for an adapter that held a stream's
        read past the read deadline, which no interface the adapter offers could end; on
        `Bandit` 1.15 no client behaviour measured does, so at the default the read ends first
        and this stands down. It stays as a backstop against an adapter that holds a read again,
        and as a bound a host can set below `:read_timeout` to close a connection whose body is
        still owed sooner than the stream's own `408` would come. The cost is per connection:
        the client's other legitimate streams still open on that connection end with it, so a
        host multiplexing streams that outlive one body read raises this. Twice the read
        deadline by default: one for the body to arrive, a second before a still-waiting read is
        taken for a hold. A DoS control, and the host's to set. The default is a chosen number
        with its reasoning beside the constant, not the adapter's default (which it was,
        unstated, for two releases).
      * `:allow_missing_content_type`: `true` or `false`, default `false` (from 1.1.0). A
        request with no `Content-Type` is refused with `415` before the body is read, like one
        whose `Content-Type` is not `application/json`. `true` serves it, as 1.0.x did. The
        specification does not ask a client to send the header, but the clients checked for
        1.1.0 all send `application/json` on every POST: the TypeScript SDK (1.30.0 measured;
        1.32.2 and 2.4.0 read), the Python SDK (1.26.0 measured; 2.3.0 read), the conformance
        suite (0.2.0-alpha.11 measured) and the Inspector (2.18.0, read). Set it for a client
        that omits the header, and know what it costs: a hop in front that inspects only
        bodies labelled JSON does not inspect an unlabelled one.

    The bytes are the ones the client sent, not a re-encoding of them. A signature covers
    bytes, so handing a hook `Jason.encode!(Jason.decode!(body))` would break every correct
    signature while looking like a fault in the host's cryptography.

    Absent, the hook is skipped and nothing changes. Present, it must be a 2-arity function or
    `init/1` raises; a wrong arity is a startup failure rather than a per-request one.

    **This package performs no cryptography.** The hook is called `:authorize_body` rather than
    `:verify_signature` because verifying a signature is the host's work; making it possible is
    this module's.

    > #### Init-time, with one caveat {: .info}
    >
    > The check runs in `init/1`. Under Plug's default compile-time initialisation that is
    > build time; a host using `init_mode: :runtime` gets it on first request instead. The
    > guarantee is "before any message is handled", which holds in both.

    ## The `:server` option: a module above the core

      * `:server`, a module, default `BeamMCP.Server`. Every message this Plug dispatches goes
        `server.handle_message(server.new(server_opts), message)` through it and through no
        literal; `server_opts` are the options that are not this Plug's own. A host that puts a
        wrapper above the core (one that answers a method itself, or holds the state of a
        multi-round-trip request the core will never hold) passes it here, and both transports
        take the same module (`BeamMCP.Transport.Stdio.run/1` reaches
        `c:BeamMCP.Server.shutdown?/1` through it too; this Plug builds one state per request
        and never asks). The callbacks are declared on `BeamMCP.Server` itself, so a wrapper
        writes `@behaviour BeamMCP.Server`.

    The check at `init/1` is structural, as `:catalog`'s is: the module compiles and exports
    `c:BeamMCP.Server.new/1` and `c:BeamMCP.Server.handle_message/2`, or `init/1` raises
    naming both. It does not ask whether the behaviour is declared: a host may wrap without
    declaring, and an option contract that rejects a correct configuration is worse than the
    check it replaced (the `:catalog` comment in `init/1` records the measurement). The seam
    carries no state and decides no authority: what a wrapper is for is the wrapper's business.

    ## What it enforces

    The list lives in **one place**: the README's "What of `2026-07-28` this transport
    implements" section, which `test/beam_mcp/readme_claims_test.exs` pins. A copy of it stood
    here until a round-3 lane found it stale -- the CHANGELOG's copy of the same table was
    updated in the same diff that left this one behind, so the package shipped two enforcement
    tables that disagreed, and the one in the code was the wrong one.

    In summary, and deliberately without the detail that would make this a third copy: every
    standard header the revision requires is required and validated against the body, in **all**
    of a header's values rather than the first; `Mcp-Param-{Name}` is validated against the
    parameters the tool's own schema marks with `x-mcp-header`; refusals are `400` with `-32020`
    (`-32022` for an unsupported version); a bad `Origin` is `403`; a non-POST is `405`; an
    unimplemented method is `404`; and an unknown *tool* is `200` carrying a JSON-RPC error,
    because the endpoint is there and the argument was wrong.

    `Mcp-Method` and `Mcp-Name` are validated against the body because the specification says
    why: a load balancer may route on the header while the server executes the body.

    ## Usage

        Bandit.child_spec(
          plug: {BeamMCP.Transport.HTTP,
                 catalog: MyApp.Catalog,
                 dispatch: &MyApp.Dispatch.call/3,
                 authorize: &MyApp.Auth.check/1,
                 allowed_origins: ["https://app.example.com"]},
          port: 4000,
          ip: {127, 0, 0, 1}
        )

    The specification says a locally-running server **SHOULD** bind to localhost rather than
    all interfaces. That is the host's `Bandit` option above; this module cannot enforce it.

    This module's initialisation checks that the catalog exports
    `c:BeamMCP.Catalog.capabilities/0` and does not call it: Plug may run it at the host's
    compile time. A catalog `BeamMCP.Server.new/1` refuses is answered `500` / `-32603` on
    every request. To refuse it at startup, put
    `{BeamMCP.Catalog, catalog: MyApp.Catalog}` before this server in the supervision tree
    (`BeamMCP.Catalog.child_spec/1`).
    """

    @behaviour Plug

    import Plug.Conn

    require Logger

    alias BeamMCP.Catalog
    alias BeamMCP.Server

    @modern_version "2026-07-28"
    @version_meta_key "io.modelcontextprotocol/protocolVersion"
    @capabilities_meta_key "io.modelcontextprotocol/clientCapabilities"
    @protocol_header "mcp-protocol-version"

    # 1 MiB of decoded body. Without a cap, a request body is an unbounded allocation an
    # unauthenticated caller controls.
    @max_body_bytes 1_048_576

    @method_not_found "Method not found:"

    # Removed from the protocol by 2026-07-28: the stateless change deleted the handshake
    # ("make MCP stateless: remove the initialize / notifications/initialized handshake") and
    # SEP-2575 deleted ping.
    #
    # This lives in the TRANSPORT and not in the core on purpose. The core is dual-era and its
    # `initialize` clause deliberately outranks `_meta`, because over stdio an initialize IS the
    # era discriminator -- that rule is documented and stdio hosts depend on it. Over HTTP there
    # is no such choice to make: this Plug stamps every request `2026-07-28`, so a method that
    # revision does not have is not found here, whatever the core would do with it on another
    # carrier. Before this, `initialize` over HTTP was answered 200 with
    # `protocolVersion: "2025-11-25"` -- a caller declaring the modern revision handed a
    # different revision's version number, while the README said it was not implemented.
    #
    # `shutdown` and `exit` are in no revision. They are this package's own, and they end a
    # stdio loop. There is no loop here and no session: the core's state is built for one
    # request and dropped with it. Until 1.0.2 a `shutdown` was answered 200 with a modern
    # result all the same, telling the caller something had ended when nothing had, and an
    # `exit` carrying an id was answered 202 with no body. The rule that holds the list: a
    # method whose clause in the core changes the state it is handed has nothing to change
    # here, so it is not a method here. A census reads those clauses from the core's source
    # and holds each one to this list.
    @not_methods_here ["ping", "initialize", "notifications/initialized", "shutdown", "exit"]

    # This Plug's own options; everything else in the keyword list belongs to the server's
    # new/1. Derived by exclusion rather than by naming what to keep: a `Keyword.take` list
    # silently dropped `tools_ttl_ms` and `tools_cache_scope` when they were added, and a test
    # caught it. `:server` is the Plug's: the module it dispatches through is not an option of
    # that module.
    @plug_opts [
      :authorize,
      :allowed_origins,
      :authorize_body,
      :read_timeout,
      :connection_timeout,
      :allow_missing_content_type,
      :server
    ]

    # The functions this Plug reaches through `:server`, and only these: one state per request,
    # so `shutdown?/1` is never asked here (stdio asks it, and validates it). Structural, at
    # init, for the reasons the `:catalog` check below gives -- `Code.ensure_compiled/1`, not
    # `ensure_loaded?/1`; the export, not the behaviour -- and a fault names both functions so
    # a host reads what a server must be from the error, not from a second document.
    @server_functions [new: 1, handle_message: 2]

    defp validate_server!(server) do
      compiled? =
        is_atom(server) and server != nil and match?({:module, _}, Code.ensure_compiled(server))

      unless compiled? and
               Enum.all?(@server_functions, fn {f, a} -> function_exported?(server, f, a) end) do
        raise ArgumentError, """
        BeamMCP.Transport.HTTP's :server option must be a module exporting new/1 and
        handle_message/2 -- BeamMCP.Server, the default, or a module above it implementing
        the BeamMCP.Server behaviour.

        Got: #{inspect(server)}
        """
      end

      server
    end

    # Extracted from `init/1` rather than inlined, and not for tidiness: adding this check
    # inline took `init/1` to a cyclomatic complexity of 11 against a limit of 9, and the gate
    # takes no baseline -- a non-zero count is a failure, not a number to hold. Extracting is
    # the fix that keeps the check; raising the limit would have been the fix that keeps the
    # number.
    #
    # Optional, so absence is fine and a wrong shape is not. Validated at init for the same
    # reason `:authorize` is: a host that mis-wires this learns at startup, not from the first
    # signed request in production.
    defp validate_allow_missing_content_type!(flag) when is_boolean(flag), do: flag

    defp validate_allow_missing_content_type!(other) do
      raise ArgumentError, """
      BeamMCP.Transport.HTTP's :allow_missing_content_type option must be true or false
      (default false: a request with no Content-Type is refused with 415).

      Got: #{inspect(other)}
      """
    end

    defp validate_authorize_body!(nil), do: nil

    defp validate_authorize_body!(fun) when is_function(fun, 2), do: fun

    defp validate_authorize_body!(other) do
      raise ArgumentError, """
      BeamMCP.Transport.HTTP's :authorize_body option must be a 2-arity function.

      It takes the Plug.Conn and the raw request body, and returns :ok or {:error, reason}:

          authorize_body: fn conn, body -> MyApp.Auth.verify(conn, body) end

      Got: #{inspect(other)}
      """
    end

    @impl Plug
    def init(opts) do
      authorize = Keyword.get(opts, :authorize)

      unless is_function(authorize, 1) do
        raise ArgumentError, """
        BeamMCP.Transport.HTTP requires an :authorize option, and it has no default.

        It must be a 1-arity function taking a Plug.Conn and returning :ok or {:error, reason}.

        This package cannot decide who may call your tools -- it has no view of your identity
        model -- but it will not serve tools/call to anyone who can reach the port either.
        Deciding is yours; not deciding is not an option this Plug offers.

        To accept every caller, say so explicitly:

            authorize: fn _conn -> :ok end
        """
      end

      authorize_body = validate_authorize_body!(Keyword.get(opts, :authorize_body))

      origins = Keyword.get(opts, :allowed_origins)

      unless origins == :any or (is_list(origins) and Enum.all?(origins, &is_binary/1)) do
        raise ArgumentError, """
        BeamMCP.Transport.HTTP requires an :allowed_origins option, and it has no default.

        The specification makes validating the Origin header a MUST, to prevent DNS rebinding
        attacks. Which origins are legitimate is something only you know.

            allowed_origins: ["https://app.example.com"]
            allowed_origins: :any    # explicit, and a decision you are making
        """
      end

      catalog = Keyword.get(opts, :catalog)

      # Checked for the behaviour, not for truthiness: `tool_catalog: true` passed the old check
      # and failed later, at the first tools/list, as an UndefinedFunctionError from inside the
      # request path. An option contract that only rejects `nil` moves the error to a worse
      # place rather than preventing it.
      # `Code.ensure_compiled/1`, not `ensure_loaded?/1`: a host whose catalog module lives in
      # the same project has not been loaded when its own supervision tree is being built, so
      # `ensure_loaded?` raised ArgumentError at build time naming a perfectly valid catalog.
      # An option contract that rejects correct configurations is worse than the truthiness
      # check it replaced.
      # STRUCTURAL ONLY, DELIBERATELY. This checks that the module exports `capabilities/0`
      # and does NOT call it. Under Plug's default initialisation this runs at the host's
      # COMPILE time, and a correct catalog that reads config or ETS would fail there -- the
      # same class as the `ensure_loaded?` defect this check already carries a comment about.
      # The map's SHAPE is refused by `BeamMCP.Server.new/1`, which is runtime. Recorded in
      # slice 008's findings (internal) as the one place "refuse at init" is
      # answered with "as much as is safe here".
      unless is_atom(catalog) and catalog != nil and
               match?({:module, _}, Code.ensure_compiled(catalog)) and
               function_exported?(catalog, :capabilities, 0) do
        raise ArgumentError, """
        BeamMCP.Transport.HTTP requires a :catalog option: a module implementing the
        BeamMCP.Catalog behaviour, that is, exporting capabilities/0.

        Got: #{inspect(catalog)}
        """
      end

      validate_dispatch_opts!(Keyword.get(opts, :dispatch_opts))

      read_timeout =
        validate_read_timeout!(Keyword.get(opts, :read_timeout, @read_timeout_default))

      connection_timeout =
        validate_connection_timeout!(
          Keyword.get(opts, :connection_timeout, @connection_timeout_factor * read_timeout)
        )

      %{
        authorize: authorize,
        authorize_body: authorize_body,
        allowed_origins: origins,
        read_timeout: read_timeout,
        connection_timeout: connection_timeout,
        allow_missing_content_type:
          validate_allow_missing_content_type!(
            Keyword.get(opts, :allow_missing_content_type, false)
          ),
        server: validate_server!(Keyword.get(opts, :server, Server)),
        # This transport serves the 2026-07-28 stateless model and refuses every other
        # revision on every POST, so the core it builds advertises exactly that -- in
        # server/discover's supportedVersions and in -32022's supported. Dual-era is a
        # stdio fact.
        server_opts:
          opts |> Keyword.drop(@plug_opts) |> Keyword.put(:supported_versions, [@modern_version])
      }
    end

    # The core refuses a reserved `:mcp` in `dispatch_opts` at `new/1`, which this transport
    # calls per request; refused here too, structurally, so a host learns it at startup and
    # not as a fault on every call. Any other shape is the core's to judge, as before.
    defp validate_dispatch_opts!([_ | _] = dispatch_opts) do
      if Keyword.keyword?(dispatch_opts) and Keyword.has_key?(dispatch_opts, :mcp) do
        raise ArgumentError,
              "BeamMCP.Transport.HTTP: :dispatch_opts must not carry :mcp, the key the " <>
                "request's context arrives under"
      end
    end

    defp validate_dispatch_opts!(_), do: :ok

    # THE ADAPTER'S OWN EXCEPTIONS GO BACK TO THE ADAPTER, AS THEMSELVES.
    #
    # Whose exception it is decides whose answer it is, and an exception raised inside a call
    # this transport makes into the adapter is the adapter's: a malformed request it has
    # rejected, a socket it has lost. Its own pipeline already handles that class -- Bandit's
    # matches `Bandit.HTTPError`, `Bandit.TransportError` and its HTTP/2 stream and connection
    # errors, and resets the stream, logs by its own `log_protocol_errors` setting and emits its
    # telemetry. Measured on Bandit 1.13.1: a mid-stream HTTP/2 HEADERS without END_STREAM
    # (malformed, RFC 9113 8.1) raised `StreamError` out of `read_body`, the rescue below took
    # it for a fault of ours because it carries no `:plug_status`, and the client got 500 /
    # -32603 with an error-level stacktrace in the host's log. "Carries no status" is a
    # property of the exception; who raised it is the property that decides.
    #
    # `adapter/1` is the one boundary: every call into the adapter goes through it (a census
    # holds that, its population derived from `Plug.Conn.Adapter`'s callbacks), and an
    # exception raised there is thrown past every rescue in this module tagged with its
    # original stacktrace, then re-raised here so the adapter's pipeline sees its own struct.
    # The 408 a read timeout raises is the one the transport still answers itself (029a's
    # contract), in `read_by_deadline/5`, by name of its status rather than of its module.
    #
    # The boundary is a `Plug.Conn` function that reaches the adapter, so it includes what Plug
    # runs on the way: `send_resp` first runs the `before_send` callbacks plugs upstream of this
    # one registered, and Plug's own cookie checks. Their exceptions are handed back too. That is
    # their owner: upstream plug code whose exception reaches the adapter's handler in any Plug
    # stack. Narrowing the boundary would mean reordering Plug's private send sequence.
    #
    # Exceptions only: an adapter that EXITS is still answered as a fault of ours (no Bandit
    # 1.13 path found that exits while the stream process lives; recorded, not decided here).
    @adapter_raised {__MODULE__, :adapter_raised}

    @impl Plug
    def call(%Plug.Conn{} = conn, opts) do
      serve(conn, opts)
    catch
      :throw, {@adapter_raised, exception, stacktrace} -> reraise exception, stacktrace
    end

    defp adapter(fun) do
      fun.()
    rescue
      exception -> throw({@adapter_raised, exception, __STACKTRACE__})
    end

    defp serve(conn, opts) do
      handle(conn, opts)
    rescue
      exception ->
        # Whatever reaches this rescue was raised by this package's own code: the adapter's
        # exceptions go back through `adapter/1`'s tag, and the host's code runs only under
        # `host_call/1` and `dispatch/3`'s host-fault rescue. So it is ours to answer, inside the
        # envelope. (This rescue once handed status-carrying exceptions on to the adapter, by
        # `Plug.Exception.status/1`, because the adapter's own read timeout and malformed-coding
        # errors arrived here; who raised it is now the rule, and the status branch has no
        # producer left.)
        fault_response(conn, exception, __STACKTRACE__, nil)
    catch
      :throw, {@adapter_raised, _exception, _stacktrace} = raised ->
        throw(raised)

      kind, reason ->
        Logger.error(BeamMCP.Fault.line(kind, reason, __STACKTRACE__))
        crash_response(conn)
    end

    # The rescue wraps the WHOLE request path, not just dispatch.
    #
    # It used to wrap `do_dispatch/3` alone, and two lanes independently walked in through the
    # gap: a non-map `params` raised in `Access.get/3`, a non-string body value raised in
    # `String.Chars`, and non-UTF-8 header bytes raised in `Jason.EncodeError` -- each landing
    # on the bare empty 500 this module exists to avoid, one of them returning no response at
    # all. Every one was in code added by the commit that fixed the *first* instance of the
    # same shape, three functions away.
    #
    # Guarding the fields the lanes found would fix those inputs. Guarding the path fixes the
    # class, including whatever nobody has thought of yet -- which is the point, because the
    # inputs are attacker-chosen and the list of them is not knowable.
    defp handle(conn, opts) do
      start = System.monotonic_time()

      with {:ok, body, conn} <- before_body(conn, opts),
           {:ok, conn} <- authorize_body(conn, body, opts.authorize_body) |> as(:authorize),
           {:ok, conn, message} <- decode(conn, body, opts),
           {:ok, conn} <- check_headers(conn, message, opts) |> as(:header) do
        dispatch(conn, message, opts)
      else
        # Every step returns the conn it was handed, and every refusal answers on THAT conn.
        # `with/else` cannot see bindings made inside the `with`, so an earlier version
        # answered on the pre-`read_body` conn and Bandit framed the next request's bytes as
        # this one's unread body. Size-dependent, so every small test passed.
        {:refused, conn, status, payload, what} ->
          refused(what, status, payload, start, opts)
          send_json(conn, status, payload)
      end
    end

    # A refusal's class, carried with it to `handle/2`, which emits the one event for it. Each
    # step of the request path names its class here, or at the site where one step refuses
    # for more than one (the body read, the decoder); a site that already named one keeps it.
    defp as({:refused, conn, status, payload}, class),
      do: {:refused, conn, status, payload, %{class: class}}

    defp as(result, _class), do: result

    # A 500 is a fault in the host's code, logged as one where it happened: not a refusal of
    # the client, and no event (BeamMCP.Refusal says why).
    defp refused(_what, 500, _payload, _start, _opts), do: :ok

    defp refused(%{class: class} = what, status, payload, start, opts) do
      BeamMCP.Refusal.emit(
        class,
        %{
          transport: :http,
          server_name: BeamMCP.Refusal.server_name(opts.server_opts),
          status: status,
          code: payload["error"]["code"]
        },
        what
        |> Map.take([:bytes])
        |> Map.put(:duration, System.monotonic_time() - start)
      )
    end

    # THE REQUEST PATH SPLITS AT THE BODY READ, and this function is that split rather than a
    # list of the sites on the near side of it.
    #
    # A refusal issued before the body has been read answers on a conn with a body still on the
    # wire. The adapter then reads it on the server's behalf: Bandit's `ensure_completed/1`
    # drains up to 8_000_000 bytes, waiting up to its 15_000 ms read timeout, so a caller
    # refused by `authorize/1` -- on the one branch this module's own docs call possibly
    # unauthenticated -- still gets the server to read megabytes for it. Above that cap the
    # drain fails, the adapter logs "Unable to read remaining data in request body" and drops
    # the connection, and the response that preceded it said nothing about the connection
    # ending, so a client with a pipelined request loses it silently.
    #
    # `connection: close` is how a response declines both. Bandit reads it in
    # `handle_keepalive/3`, sets `keepalive: false`, and `ensure_completed/1` then returns
    # without reading anything. Measured both ways in
    # slice 003's record `probe-d-bandit-drain-limits.txt` (internal).
    #
    # WHY THIS SHAPE AND NOT `close_after/1` AT EACH SITE. The population is the steps of this
    # function, derived rather than listed. Two commands, and what each is for:
    #
    #     $ grep -n 'defp before_body' -A 10 lib/beam_mcp/transport/http.ex
    #         -- the steps on the near side of the read, and the read itself
    #     $ grep -n '{:refused,' lib/beam_mcp/transport/http.ex
    #         -- every refusal site in the module, to be placed against those steps
    #
    # A COUNT IS NOT A CHECK, and this comment says so because the first version of it got the
    # count wrong, and the second version went stale when a release added sites. BOTH greps
    # match this comment quoting them, which is a self-correction this repository has already
    # recorded once and reproduced here. The second returns twenty-six lines at the time of
    # writing, of which three are not refusal sites at all: the quotation above, `handle/2`'s
    # `else` answering one, and the line just below that closes one. Read where each of the
    # rest lands; do not count them.
    #
    # THIRTEEN refusal sites are at or before the body read: the Origin 400 (not UTF-8) and
    # 403, the 405, the 411, the 413 for a declared length over the cap (1.1.0), the two 415s
    # (a content coding, a media type), `authorize/1`'s 500, its 403 and its
    # contract-violation 403, and `read_body_bounded/2`'s own 400, 413 and 408. When this was derived there were seven,
    # and exactly one of them -- the 413 -- called `close_after/1` for itself; the other six
    # did not. Fixing the named ones and leaving the rest is how the same header defect was
    # found twice in this module already, so a step added to this function inherits the
    # behaviour instead of needing a new finding -- the 411, the 408 and the two 415s did.
    #
    # `decode/2` and everything after it are on the far side: the body is read by then, the
    # connection is clean, and a refusal there keeps it. That is pinned in both directions.
    defp before_body(conn, opts) do
      result =
        with {:ok, conn} <- check_origin(conn, opts.allowed_origins) |> as(:origin),
             {:ok, conn} <- check_method(conn) |> as(:method),
             {:ok, conn} <- check_length_declared(conn) |> as(:framing),
             {:ok, conn} <- check_content_coding(conn) |> as(:content_coding),
             {:ok, conn} <-
               check_content_type(conn, opts.allow_missing_content_type) |> as(:content_type),
             {:ok, conn} <- check_one_line_each(conn) |> as(:header),
             {:ok, conn} <- check_header_text(conn) |> as(:header),
             conn = one_spelling(conn),
             {:ok, conn} <- authorize(conn, opts.authorize) |> as(:authorize),
             # Last before the read: every other refusal keeps its precedence, and a body
             # over the cap by its own account is not read.
             {:ok, conn} <- check_length_within(conn) do
          read_body_bounded(conn, opts.read_timeout, opts.connection_timeout)
        end

      case result do
        {:refused, conn, status, payload, what} ->
          {:refused, close_after(conn), status, payload, what}

        ok ->
          ok
      end
    end

    # The adapter's reason for a failed read, as a word: `closed`, `timeout`. A reason that is
    # not an atom is not written into an answer.
    defp read_error(reason) when is_atom(reason), do: Atom.to_string(reason)
    defp read_error(_reason), do: "the read failed"

    # Answering a crash must not itself crash: the payload is a constant, so there is nothing
    # in it that can fail to encode.
    # A fault of this package's own code: logged with arities only, answered -32603 inside the
    # envelope. The status it may carry is not consulted: the adapter's status-carrying
    # exceptions (its read timeout, a malformed transfer coding) no longer arrive here, they go
    # back through `adapter/1`, and a status on an exception this package raised is not the
    # adapter speaking.
    defp fault_response(conn, exception, stacktrace, id) do
      Logger.error(BeamMCP.Fault.line(:error, exception, stacktrace))
      send_json(conn, 500, error(id, -32_603, "Internal error"))
    end

    defp crash_response(conn) do
      send_json(conn, 500, %{
        "jsonrpc" => "2.0",
        "id" => nil,
        "error" => %{"code" => -32_603, "message" => "Internal error"}
      })
    end

    # -- the spec's MUSTs, in the order a request meets them ---------------------------------

    # "Servers MUST validate the Origin header on all incoming connections to prevent DNS
    # rebinding attacks. If the Origin header is present and invalid, servers MUST respond
    # with HTTP 403 Forbidden." An absent Origin is not an invalid one -- non-browser clients
    # send none -- so absence passes and presence is checked.
    #
    # EVERY Origin header is checked, not the first. A lane sent a good one followed by a bad
    # one and got 200 with tools/call executed; reversed, 403. Order-dependent validation is
    # not validation, and intermediaries do merge and append this header.
    # THE THREE DECISIONS THIS HOOK FORCED, ANSWERED HERE RATHER THAN LEFT TO FALL OUT.
    #
    # (a) WHERE IT RUNS. In `handle/2`, between `before_body/2` and `decode/2` -- not inside
    #     `before_body/2`. Two reasons, and the second is the load-bearing one:
    #
    #     It must precede the decode, because the second argument is the bytes the client
    #     sent. A signature covers bytes; a hook handed a re-encoding of them rejects every
    #     correct signature and presents as a fault in the host's cryptography.
    #
    #     And `before_body/2` is not a list of steps, it is the SPLIT at the body read: its
    #     contract is that everything inside it is on the near side, and its `case` applies
    #     `close_after/1` to every refusal it produces. Putting a post-read hook inside it
    #     would inherit that closure and quietly falsify the invariant the function documents.
    #     `check_headers/3` is on the far side but runs after `decode/2`, so it is too late.
    #     Between the two is the only position that is both after the read and before the parse.
    #
    # (b) STATUS. 403 for a refusal, 500 for a hook that raises -- identical to `authorize/1`
    #     at every point. Two hooks answering the same question differently would make the
    #     status a hint about WHICH check failed, and the contract for both is that the caller
    #     learns nothing. A distinct code would be exactly the leak the opacity rule forbids.
    #
    # (c) NO `connection: close`. This is the one place the answer differs from `authorize/1`,
    #     and it differs because the fact underneath it does. A pre-read refusal answers over a
    #     body still on the wire, so the adapter drains it on the server's behalf; that is what
    #     `close_after/1` declines. Here the body is already read: the connection is clean and
    #     an ordinary response is possible. `before_body/2`'s own comment states the invariant
    #     -- "everything after it is on the far side: the body is read by then, the connection
    #     is clean, and a refusal there keeps it. That is pinned in both directions." Closing
    #     here would break that pin rather than honour it, and would cost a keep-alive
    #     connection per refusal for no gain.
    defp authorize_body(conn, _body, nil), do: {:ok, conn}

    defp authorize_body(conn, body, authorize_body_fun) do
      case host_call(fn -> authorize_body_fun.(conn, body) end) do
        {__MODULE__, :host_fault, kind, reason, stacktrace} ->
          Logger.error(BeamMCP.Fault.line(kind, reason, stacktrace))
          {:refused, conn, 500, error(nil, -32_603, "Internal error")}

        :ok ->
          {:ok, conn}

        {:error, reason} ->
          Logger.info(fn ->
            "beam_mcp: refused by host authorize_body/2: #{BeamMCP.Fault.brief(reason)}"
          end)

          {:refused, conn, 403, error(nil, -32_600, "Forbidden")}

        other ->
          # Same fail-closed shape as `authorize/1`: a host returning neither :ok nor
          # {:error, _} has a bug, and guessing which way it meant would be answering an
          # authorization question on its behalf.
          Logger.error(fn ->
            "beam_mcp: authorize_body/2 must return :ok or {:error, reason}, got: #{BeamMCP.Fault.shape(other)}"
          end)

          {:refused, conn, 403, error(nil, -32_600, "Forbidden")}
      end
    end

    defp check_origin(conn, :any), do: {:ok, conn}

    defp check_origin(conn, allowed) do
      case header_values(conn, "origin") do
        :invalid_bytes ->
          {:refused, conn, 400, header_error(nil, "Origin header value is not valid UTF-8")}

        [] ->
          {:ok, conn}

        origins ->
          if Enum.all?(origins, &(&1 in allowed)),
            do: {:ok, conn},
            else: {:refused, conn, 403, error(nil, -32_600, "Origin not allowed")}
      end
    end

    # "The client MUST use HTTP POST to send JSON-RPC messages."
    defp check_method(%Plug.Conn{method: "POST"} = conn), do: {:ok, conn}

    # The method is not written back: it is the client's bytes, and one that is not UTF-8
    # could not be encoded into this answer (500, and an error line in the host's log for
    # each such request, before `authorize/1`).
    defp check_method(conn) do
      {:refused, put_resp_header(conn, "allow", "POST"), 405,
       error(nil, -32_600, "Method not allowed; use POST")}
    end

    # ONE LINE EACH. `Mcp-Protocol-Version`, `Mcp-Method`, `Mcp-Name` and every
    # `Mcp-Param-{Name}` carry one value, and a field that is one value is sent on one line
    # (RFC 9110, 5.3). Every line was compared with the body, so two equal lines were served;
    # the host's hook read a list of two, and the rule this module's own page gives,
    # `get_req_header(conn, "mcp-name") == ["wipe"]`, did not fire for them. A hop that joins
    # repeated lines reads `wipe, wipe`. Refused before the hook runs, so the hook is never
    # handed a list it has to think about.
    defp check_one_line_each(%{req_headers: headers} = conn) do
      names = for {name, _value} <- headers, match?("mcp-" <> _, name), do: name

      case names -- Enum.uniq(names) do
        [] ->
          {:ok, conn}

        [name | _] ->
          {:refused, conn, 400,
           header_error(nil, "#{shown_name(name)} is sent on more than one line")}
      end
    end

    # TEXT, OR NOT A VALUE. Every `Mcp-*` header this module reads is text, and one whose
    # bytes are not UTF-8 was refused where it was read, which for a parameter is after the
    # hooks: `authorize/1` was handed the bytes as sent. Refused here, so a hook is never
    # handed an `Mcp-*` value that is no value of its header.
    #
    # AS SENT AND AS IT DECODES. The first version read the value as sent, and a value in
    # the encoded form is ASCII as sent whatever it holds: `=?base64?/w==?=` passed, and the
    # hook was handed a value that is the byte 0xFF to anyone who decodes it, as the pages
    # tell a hook to. A header that may be encoded is asked both ways.
    defp check_header_text(%{req_headers: headers} = conn) do
      case for {"mcp-" <> _ = name, value} <- headers, not header_text?(name, value), do: name do
        [] ->
          {:ok, conn}

        [name | _] ->
          {:refused, conn, 400, header_error(nil, "#{shown_name(name)} is not valid UTF-8")}
      end
    end

    defp header_text?(name, value),
      do: String.valid?(value) and String.valid?(decode_header_value(name, value))

    # A header's name in an answer: the adapter lower-cases a name and holds it to a token,
    # and a conn built any other way is not trusted to have.
    defp shown_name(name) do
      if byte_size(name) <= 64 and Regex.match?(~r/\A[a-z0-9-]+\z/, name),
        do: "the #{name} header",
        else: "an Mcp header"
    end

    # A body must declare its length. An MCP request is one complete JSON message under a 1 MiB
    # cap, and a chunked transfer coding buys it nothing -- while it defeats every whole-body
    # bound: the adapter reads a chunked body chunk by chunk, each chunk on its own clock, and
    # gathers chunks until the length asked for is filled, so a client sending one byte per
    # chunk resets the deadline with every byte (measured: served after 43 s under a 15 s
    # deadline). Refused before the body is read, with 411, so the bound below is the whole
    # body's for every request that gets to it.
    # A body that says it is longer than the cap is refused before a byte of it is read. Over
    # HTTP/2 the adapter hands a read up to the stream's whole receive window in one piece (what
    # a read holds before the 413 below, in `read_by_deadline/5`, is the cap plus that window,
    # 14 MiB under a 16 MiB window, measured), and a read's `:length` does not bound it; a
    # declared length is the one thing the Plug has before the first read. So a client that
    # declares its length, as an honest one does, is refused for it with nothing read, on both
    # protocols. One that declares a false length, or none over HTTP/2, still meets the cap at
    # the read. A value that is not a length (no digits, a sign, two values) is not judged here:
    # the adapter frames the body, and the read is bounded as before.
    defp check_length_within(conn) do
      over =
        conn
        |> get_req_header("content-length")
        |> Enum.any?(&(declared_length(&1) > @max_body_bytes))

      if over, do: too_large(conn), else: {:ok, conn}
    end

    # The declared length when the value is decimal digits and nothing else (an optional run of
    # spaces or tabs around them), else 0, which no cap refuses. Read at most 20 digits: a
    # value longer than that is past any cap and is not turned into a large integer.
    defp declared_length(value) do
      case Regex.run(~r/\A[ \t]*([0-9]+)[ \t]*\z/, value, capture: :all_but_first) do
        [digits] when byte_size(digits) > 20 -> @max_body_bytes + 1
        [digits] -> decimal(digits, 0)
        nil -> 0
      end
    end

    defp decimal(<<d, rest::binary>>, sum), do: decimal(rest, sum * 10 + (d - ?0))
    defp decimal(<<>>, sum), do: sum

    defp check_length_declared(conn) do
      case get_req_header(conn, "transfer-encoding") do
        [] ->
          {:ok, conn}

        _chunked ->
          {:refused, conn, 411,
           error(
             nil,
             -32_600,
             "Request body must declare its length: transfer-encoding is refused"
           )}
      end
    end

    # WHAT THE BODY SAYS IT IS. The body is read as UTF-8 JSON and as nothing else: no
    # coding is undone and no other media type is parsed. Until 1.0.2 the two headers that
    # say what a body is were never read, so a `tools/call` sent as `text/plain`, or marked
    # `content-encoding: gzip` over plain JSON, was answered 200 and the tool ran. A hop in
    # front that inspects the bodies it is told are JSON inspected none of those, and one
    # that undoes a coding before it looks was looking at something else. A request that
    # says its body is not what this server will read it as is refused with 415 (RFC 9110
    # 15.5.16, which also asks for the two response headers), before the body is read and
    # before the host's hook is asked.
    #
    # `identity` names no coding and is admitted, alone. Every line is read: a second line
    # that names a coding is a coding.
    defp check_content_coding(conn) do
      if Enum.all?(get_req_header(conn, "content-encoding"), &identity?/1) do
        {:ok, conn}
      else
        {:refused, put_resp_header(conn, "accept-encoding", "identity"), 415,
         error(
           nil,
           -32_600,
           "Request Content-Encoding is refused: the body is read as sent, and no coding is undone"
         )}
      end
    end

    # Optional whitespace around a field value (spaces and tabs) is not part of it.
    @identity ~r/\A[ \t]*identity[ \t]*\z/i

    defp identity?(value), do: Regex.match?(@identity, value)

    # The media type is `application/json`, with no parameter or with `charset=utf-8` and
    # no other. That is one reading: a `charset` naming anything else says the bytes are not
    # what this server decodes them as, and a parameter this server does not know, a second
    # `charset`, a second type or a second line is a value two readers can take two ways.
    # The refusal does not repeat the header.
    #
    # A REQUEST WITH NO CONTENT-TYPE IS REFUSED (from 1.1.0), with the same 415. Neither
    # revision of the specification asks a client to send one, which is why 1.0.x served it;
    # but every client checked sends `application/json` on every POST (the TypeScript and
    # Python SDKs and the conformance suite measured, the Inspector read), so the refusal costs those clients
    # nothing, and an unlabelled body is one a hop that inspects only what is labelled JSON
    # does not inspect. `allow_missing_content_type: true` serves it as 1.0.x did, for a host
    # whose client omits the header. RFC 9110 8.3 lets a recipient treat an unlabelled body
    # as application/octet-stream, which this server does not read.
    @json_type ~r/\A[ \t]*application\/json(?:[ \t]*;[ \t]*charset=(?:utf-8|"utf-8"))?[ \t]*\z/i

    defp check_content_type(conn, allow_missing?) do
      case get_req_header(conn, "content-type") do
        [] ->
          if allow_missing?, do: {:ok, conn}, else: missing_type(conn)

        [value] ->
          if Regex.match?(@json_type, value), do: {:ok, conn}, else: unsupported_type(conn)

        _several ->
          unsupported_type(conn)
      end
    end

    defp missing_type(conn) do
      {:refused, put_resp_header(conn, "accept", "application/json"), 415,
       error(
         nil,
         -32_600,
         "Request has no Content-Type; the body is read only as application/json, " <>
           "and is not read"
       )}
    end

    defp unsupported_type(conn) do
      {:refused, put_resp_header(conn, "accept", "application/json"), 415,
       error(
         nil,
         -32_600,
         "Request Content-Type is not application/json (with charset utf-8 or none); " <>
           "the body is not read"
       )}
    end

    # The host decides who may call. What it returns MUST NOT reach the caller: an earlier
    # version interpolated `inspect(reason)` into the 403 body, and a lane recovered a planted
    # bearer token and database URL from it -- pre-authentication, on the one branch that is
    # by definition unauthenticated. The reason goes to the log, where the host can see it.
    defp authorize(conn, authorize_fun) do
      case host_call(fn -> authorize_fun.(conn) end) do
        {__MODULE__, :host_fault, kind, reason, stacktrace} ->
          Logger.error(BeamMCP.Fault.line(kind, reason, stacktrace))
          {:refused, conn, 500, error(nil, -32_603, "Internal error")}

        :ok ->
          {:ok, conn}

        {:error, reason} ->
          Logger.info(fn ->
            "beam_mcp: refused by host authorize/1: #{BeamMCP.Fault.brief(reason)}"
          end)

          {:refused, conn, 403, error(nil, -32_600, "Forbidden")}

        other ->
          # A host returning neither :ok nor {:error, _} has a bug. Fail closed and log it,
          # rather than crashing with a WithClauseError and a bare 500.
          Logger.error(fn ->
            "beam_mcp: authorize/1 must return :ok or {:error, reason}, got: #{BeamMCP.Fault.shape(other)}"
          end)

          {:refused, conn, 403, error(nil, -32_600, "Forbidden")}
      end
    end

    # The connection deadline is derived from the body-read deadline: two of it by default.
    # One `read_timeout` is the whole-body deadline the loop enforces; a read still blocked a
    # second `read_timeout` later is not a slow legitimate body (the loop answers those, per
    # DATA frame) but a stream held by control frames alone, so its connection -- if nothing
    # else on it is still within its own deadline -- is closed. A host multiplexing streams
    # that legitimately outlive one body read raises it; it is a DoS bound, not an SLA.

    @doc "The connection deadline in milliseconds when `connection_timeout:` is not given: twice `read_timeout`."
    @spec connection_timeout_factor() :: pos_integer()
    def connection_timeout_factor, do: @connection_timeout_factor

    defp validate_connection_timeout!(ms) when is_integer(ms) and ms > 0, do: ms

    defp validate_connection_timeout!(other) do
      raise ArgumentError, """
      BeamMCP.Transport.HTTP's :connection_timeout must be a positive integer of milliseconds --
      got #{inspect(other)}. The default is #{@connection_timeout_factor} times :read_timeout.
      """
    end

    defp validate_read_timeout!(ms) when is_integer(ms) and ms > 0, do: ms

    defp validate_read_timeout!(other) do
      raise ArgumentError, """
      BeamMCP.Transport.HTTP's :read_timeout must be a positive integer of milliseconds --
      the whole-body deadline after which a client still sending its body is answered 408.
      The default is #{@read_timeout_default}.

      Got: #{inspect(other)}
      """
    end

    @doc "The whole-body read deadline in milliseconds when `read_timeout:` is not given: `#{@read_timeout_default}`."
    @spec read_timeout_default() :: pos_integer()
    def read_timeout_default, do: @read_timeout_default

    # THE WHOLE-BODY DEADLINE IS THIS PACKAGE'S, NOT THE ADAPTER'S. `read_body/2`'s
    # `:read_timeout` is a per-read clock, and a body over the adapter's read length is two
    # reads -- a 1,048,576-byte body got up to two full deadlines (measured 1,909 ms for
    # 1,000). So the body is read in pieces against one monotonic deadline: each read is given
    # what remains of it, and a read that outlives it is answered 408 here, with the same
    # error object every refusal carries, the connection closed as for every refusal in front
    # of the decode. The reads sum to at most the cap over HTTP/1: the server reads exactly
    # the cap and no more before a 413, as the README measures. Over HTTP/2 a read returns
    # whatever the adapter had queued for the stream, merged into one piece, so the read is
    # the cap plus the piece that crosses it, and the 413 comes at that piece. A piece is not
    # one frame: Bandit 1.15 holds DATA back for a stream with sixteen messages unread and
    # releases it as one binary, bounded by the stream's receive window (measured up to
    # 425,984 bytes past the cap with its defaults, and 14,680,064 under a 16 MiB window;
    # this comment said "at most 16 KiB" until 1.0.2). The length asked for cannot bound it:
    # the adapter returns after the first message whatever its size.
    @read_piece 65_536

    defp read_body_bounded(conn, read_timeout, connection_timeout) do
      deadline = System.monotonic_time(:millisecond) + read_timeout
      # Over HTTP/2 the adapter's receive is not ours to interrupt (029a). Before Bandit 1.14
      # control frames alone held it past its deadline; on 1.15, the floor, none measured does.
      # The connection can be ended, though: a watchdog closes it at the connection deadline if
      # the read is still waiting and nothing else on the connection is still within its own
      # deadline -- a backstop against an adapter that holds the read again, and a bound a host
      # can set below the read deadline. Armed only over HTTP/2; over HTTP/1 the loop below
      # bounds every read.
      watchdog = arm_connection_watchdog(conn, connection_timeout)

      try do
        read_by_deadline(conn, deadline, read_timeout, "", 0)
      after
        disarm_connection_watchdog(watchdog)
      end
    end

    defp read_by_deadline(conn, deadline, read_timeout, acc, size) do
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        timed_out(conn, read_timeout)
      else
        http1 = http_protocol(conn) != :"HTTP/2"
        length = piece_length(http1, size)

        try do
          adapter(fn ->
            read_body(conn, length: length, read_length: @read_piece, read_timeout: remaining)
          end)
        catch
          # The adapter's read timeout is the one adapter exception this transport answers
          # itself: 029a's whole-body deadline is the package's contract, and its 408 is a
          # JSON-RPC refusal the client can read. Every other one goes back to the adapter.
          :throw, {@adapter_raised, exception, _stacktrace} = raised ->
            if Plug.Exception.status(exception) == 408,
              do: timed_out(conn, read_timeout),
              else: throw(raised)
        else
          {:ok, piece, conn} when size + byte_size(piece) > @max_body_bytes ->
            too_large(conn)

          {:ok, piece, conn} ->
            {:ok, acc <> piece, conn}

          # More remains. Over the cap, or exactly at it when this read asked for nothing more
          # (a length of zero is the question "is the body complete?", and `:more` is no): 413.
          {:more, piece, conn} when size + byte_size(piece) > @max_body_bytes ->
            too_large(conn)

          {:more, piece, conn} when length == 0 and byte_size(piece) == 0 and http1 ->
            too_large(conn)

          # The body so far is one binary, appended in place, never an iolist: over HTTP/2 each
          # DATA frame is a read, and a list cell per frame let a million one-byte frames hold
          # ~56 MiB under a 1 MiB cap, and empty frames grow the list with nothing counted
          # against the cap (the class Bandit fixed in its own reader, GHSA-jwh3-j29h-qfmw; a
          # review lane found it one level up). An appended binary holds the bytes received.
          {:more, piece, conn} ->
            read_by_deadline(conn, deadline, read_timeout, acc <> piece, size + byte_size(piece))

          {:error, reason} ->
            {:refused, conn, 400,
             error(nil, -32_700, "Could not read request body: #{read_error(reason)}"),
             %{class: :read_failed}}
        end
      end
    end

    # The process-dictionary key under which each reading stream publishes its connection
    # deadline, so a sibling's watchdog can read it without a registry or a process this
    # package owns. Namespaced by this module.
    @conn_deadline_key {__MODULE__, :connection_deadline}

    # Arm the connection watchdog for an HTTP/2 body read, and return what disarms it. The
    # stream records its own connection deadline in its process dictionary and spawns a
    # watchdog that closes the whole connection at the connection deadline IF the read is
    # still blocked and no other stream on the connection is still within its own deadline.
    # Over HTTP/1 the loop bounds every read, so nothing is armed.
    defp arm_connection_watchdog(conn, connection_timeout) do
      if http_protocol(conn) == :"HTTP/2" and is_integer(connection_timeout) do
        arm_watchdog_on(connection_pid(), connection_timeout)
      else
        :not_armed
      end
    end

    defp arm_watchdog_on(nil, _connection_timeout), do: :not_armed

    defp arm_watchdog_on(conn_pid, connection_timeout) do
      deadline = System.monotonic_time(:millisecond) + connection_timeout
      Process.put(@conn_deadline_key, deadline)
      stream = self()

      # The watchdog monitors its stream: the `after` that disarms it does not run when the
      # stream is killed (a client that closes the socket mid-read takes the stream down with
      # the connection, and Bandit's stream process does not trap exits), and an unmonitored
      # watchdog then lived to the connection deadline, one per such stream, outside every
      # limit the host sets (a review lane). On the stream's `:DOWN` it stands down.
      watchdog =
        spawn(fn ->
          ref = Process.monitor(stream)
          watch_connection(conn_pid, stream, ref, deadline)
        end)

      {:armed, watchdog}
    end

    defp disarm_connection_watchdog(:not_armed), do: :ok

    defp disarm_connection_watchdog({:armed, watchdog}) do
      Process.delete(@conn_deadline_key)
      send(watchdog, :stand_down)
      :ok
    end

    # The connection process is the socket handler the stream process is linked to: a
    # `ThousandIsland.Handler` GenServer whose `$initial_call` names its module (over HTTP/2,
    # `Bandit.DelegatingHandler`). Identified not by that name but by the callback the close
    # relies on -- `handle_shutdown/2`, which writes the GOAWAY -- so the lever is an OTP
    # interface on the process (`GenServer.stop/3`, below), not a forged adapter message, and
    # is not coupled to one adapter's module names.
    defp connection_pid do
      {:links, links} = Process.info(self(), :links)

      Enum.find(links, fn
        pid when is_pid(pid) -> shutdown_handler?(pid)
        _ -> false
      end)
    end

    defp shutdown_handler?(pid) do
      case Process.info(pid, :dictionary) do
        {:dictionary, dict} ->
          case Keyword.get(dict, :"$initial_call") do
            {mod, _, _} -> function_exported?(mod, :handle_shutdown, 2)
            _ -> false
          end

        _ ->
          false
      end
    end

    # Waits until the latest connection deadline among the streams still reading on this
    # connection, then closes the connection -- unless the stream stood down first (its read
    # returned). Closing is `GenServer.stop(conn, :shutdown)`, which runs the handler's own
    # orderly termination: a GOAWAY(NO_ERROR) the client can read, then the socket closed.
    # The other streams on the connection die with it; that is the stated cost.
    defp watch_connection(conn_pid, stream, ref, deadline) do
      wait = deadline - System.monotonic_time(:millisecond)

      receive do
        :stand_down -> :ok
        {:DOWN, ^ref, :process, ^stream, _reason} -> :ok
      after
        max(wait, 0) -> on_deadline(conn_pid, stream, ref)
      end
    end

    # At a stream's connection deadline: close the connection if a stream is still held, or
    # wait longer if a sibling is still within its own deadline. If our own stream finished
    # between the timeout firing and here, its key is gone, `latest_live_deadline` returns nil,
    # and a clean connection is never closed. A deadline still present and past means held.
    defp on_deadline(conn_pid, stream, ref) do
      now = System.monotonic_time(:millisecond)

      case latest_live_deadline(conn_pid) do
        nil -> :ok
        latest when latest > now -> watch_connection(conn_pid, stream, ref, latest)
        _past -> GenServer.stop(conn_pid, :shutdown, 5_000)
      end
    end

    # The latest connection deadline recorded by any stream still reading on this connection,
    # or nil if none is. Reads each linked stream's process dictionary; a stream that has
    # finished its read has deleted its key, so only streams still within or past their own
    # deadline are counted. A sibling still in the future keeps the connection open.
    defp latest_live_deadline(conn_pid) do
      case Process.info(conn_pid, :links) do
        {:links, links} ->
          case Enum.flat_map(links, &stream_deadline/1) do
            [] -> nil
            deadlines -> Enum.max(deadlines)
          end

        _ ->
          nil
      end
    end

    # The connection deadline a linked stream process has published, or `[]` for a link that
    # is not a reading stream (the socket port, or a stream past its read).
    defp stream_deadline(pid) when is_pid(pid) do
      with {:dictionary, dict} <- Process.info(pid, :dictionary),
           {_key, deadline} <- List.keyfind(dict, @conn_deadline_key, 0) do
        [deadline]
      else
        _ -> []
      end
    end

    defp stream_deadline(_not_a_pid), do: []

    # How much one read asks for. Over HTTP/1 a piece, or what is left under the cap -- zero at
    # the cap, so the last read answers whether the body is complete. Over HTTP/2 always below
    # zero: the adapter gathers DATA frames inside one read until the frames gathered EXCEED
    # the length asked for, each frame on its own clock -- a review lane dripped one byte per
    # frame and was served after 20 s under a 300 ms deadline -- so the length is set where
    # any frame exceeds it. Zero was the first cut, and an EMPTY frame does not exceed zero:
    # a drip of empty frames held the read (2,321 ms for 300) and grew the adapter's
    # accumulator by one empty binary per frame. Below zero, every DATA frame returns to this
    # loop's clock, and an empty `:more` is the adapter's per-read timeout, not "more
    # remains". A body at the cap is then refused by the size rule on the next frame, or
    # accepted when the stream ends.
    #
    # What this cannot reach: a frame that carries no DATA. Its effect on the read is the
    # adapter's, inside a receive that nothing outside it can end through an interface the
    # adapter offers. Two levers exist and both are declined: forging the adapter's own
    # message into the stream process's mailbox couples this package to a private protocol
    # that a release of the adapter can change silently; ending the stream process gives the
    # client no answer at all (the adapter forgets the stream and drops its frames). Before
    # `Bandit` 1.14 a WINDOW_UPDATE re-armed the adapter's wait for the whole of what this call
    # gave it, so one such frame per deadline held the stream indefinitely (and a HEADERS
    # without END_STREAM did the same until 1.13, which now raises a stream error for it that
    # `adapter/1` hands back). 1.14 bounds the read by the timeout given (GHSA-p2qv-vx88-385x),
    # and on 1.15, this package's floor, WINDOW_UPDATE, PING, SETTINGS and PRIORITY frames were
    # each measured answered at the deadline; tests pin each, so an adapter release that holds
    # the read again fails the gate. The connection watchdog above stays as the backstop.
    defp piece_length(true, size), do: min(@read_piece, @max_body_bytes - size)
    defp piece_length(false, _size), do: -1

    defp too_large(conn) do
      {:refused, conn, 413, error(nil, -32_600, "Request body exceeds #{@max_body_bytes} bytes"),
       %{class: :body_size}}
    end

    defp timed_out(conn, read_timeout) do
      {:refused, conn, 408,
       error(nil, -32_600, "Request body not received within #{read_timeout} ms"),
       %{class: :read_timeout}}
    end

    defp decode(conn, "", _opts) do
      {:refused, conn, 400, error(nil, -32_700, "Parse error: empty body"),
       %{class: :not_json, bytes: 0}}
    end

    # `BeamMCP.JSON.decode/2` bounds the nesting, the numbers and the values before the decoder
    # runs; the body has been read in full by now (it is under the size cap), so this refusal
    # keeps the connection. The values a body may carry are the catalog's answer for it
    # (`BeamMCP.Catalog.max_values/2`), the stdio transport's too; the catalog is host code,
    # so it is asked through the guard every host call goes through, and a fault in it is
    # answered as one.
    defp decode(conn, body, opts) do
      catalog = opts.server_opts[:catalog]

      max = fn survey ->
        host_call(fn -> BeamMCP.Catalog.max_values(catalog, survey) end)
      end

      case BeamMCP.JSON.decode(body, max) do
        {:error, reason} ->
          {:refused, conn, refused_status(reason), refusal(reason),
           %{class: BeamMCP.Refusal.class(reason), bytes: byte_size(body)}}

        {:ok, message} ->
          with {:refused, conn, status, payload, what} <- decoded(conn, message),
               do: {:refused, conn, status, payload, Map.put(what, :bytes, byte_size(body))}
      end
    end

    defp decoded(conn, message) do
      case message do
        # An id is a string or an integer (the rule and its reasons are on the core's first
        # clause for a message). Refused here, ahead of the header checks, because each of
        # those answers with the message's id, and what is not an id is not handed back.
        %{"id" => id} when not (is_binary(id) or is_integer(id)) ->
          {:refused, conn, 400,
           error(nil, -32_600, "Invalid Request: id must be a string or an integer"),
           %{class: :id}}

        %{} ->
          {:ok, conn, message}

        other ->
          {:refused, conn, 400,
           error(nil, -32_600, "Expected a JSON object, got #{BeamMCP.JSON.type_of(other)}"),
           %{class: :not_json}}
      end
    end

    # A fault in the host's catalog, met while the count was asked, is the host's: 500.
    defp refused_status({:budget, _fault, _id}), do: 500
    defp refused_status(_reason), do: 400

    defp refusal({:nesting, _depth, max}),
      do: error(nil, -32_600, "Request body nests deeper than #{max} levels")

    defp refusal({:duplicate_key, key}),
      do: error(nil, -32_600, "Request body repeats a key: duplicate key #{inspect(key)}")

    # Valid JSON, refused by a bound: -32600 naming it, as the two above, not a parse error.
    defp refusal({:number_too_long, max}),
      do: error(nil, -32_600, "Request body carries a number longer than #{max} characters")

    # The request's id when the body names one, once, as a string or an integer: the survey
    # that asked for the count read it, so the client can match the refusal.
    defp refusal({:value_count, values, max, id}),
      do: error(id, -32_600, "Request body carries #{values} values, past the #{max} it may")

    defp refusal({:budget, {__MODULE__, :host_fault, kind, reason, stacktrace}, id}) do
      Logger.error(BeamMCP.Fault.line(kind, reason, stacktrace))
      error(id, -32_603, "Internal error")
    end

    defp refusal(_not_json), do: error(nil, -32_700, "Parse error: body is not valid JSON")

    # -- header validation ------------------------------------------------------------------
    #
    # "Servers that process the request body MUST reject requests where the values specified in
    # the headers do not match the corresponding values in the request body. This prevents
    # potential security vulnerabilities when different components in the network rely on
    # different sources of truth (e.g., a load balancer routing on the header value while the
    # MCP server executes based on the body value)."
    #
    # Two derivations, and getting the second one wrong is what round 3 found.
    #
    # WHICH HEADERS ARE READ is derived from the code: `header_values/2` is the caller of
    # `get_req_header/2` for every header compared with the body, and every comparison is
    # `Enum.all?` over all values. (Three headers are read before the body by checks of their
    # own, each over every line: `transfer-encoding`, `content-encoding`, `content-type`.) A header whose
    # first value satisfies this server while a later one is what the hop in front routes on is
    # the smuggling the text above exists to stop, and the first version of this module read
    # only the first value of four headers.
    #
    # WHICH MIRRORED PARAMETERS ARE REQUIRED is derived from the tool's `inputSchema`, NOT from
    # the headers the caller happened to send. Deriving it from the request looked like the
    # same "derive the population" move and is the opposite of it: the spec's fourth
    # server-behaviour row is "client omits header but value is in body -> server MUST reject",
    # which is unenforceable if the caller's own headers define the set. Omitting
    # `Mcp-Param-Region` while the body carried `region` returned 200 and dispatched.
    # EVERY header read in this module routes through here, which is what makes this the one
    # place the class is closed rather than the one echo site that happened to be reachable.
    #
    # A value that is not valid UTF-8 cannot be carried by this protocol: it cannot be compared
    # against a JSON body value, and -- the defect this closes -- it cannot be ENCODED into the
    # refusal that reports it. `compare_versions/3` reflected the refused values in
    # `data.requested`, so `Jason.encode!` raised `Jason.EncodeError` inside `send_json/3`,
    # outside every inner rescue, and `call/2`'s rescue turned the caller's own 400 into a 500
    # with an error-level stacktrace in the host's log. Unauthenticated and attacker-reachable.
    #
    # Refusing at the READ rather than at the echo is what makes a new echo site inherit this.
    # The population is not a list here: it is exactly the set of headers this module reads,
    # because this is the function it reads them with.
    defp header_values(conn, name) do
      case get_req_header(conn, name) do
        values -> if Enum.all?(values, &String.valid?/1), do: values, else: :invalid_bytes
      end
    end

    # "For headers that permit the Base64 sentinel encoding (Mcp-Name and Mcp-Param-{Name}),
    # servers MUST decode encoded values before comparing them to the body value."
    #
    # THAT SET AND NO OTHER. Decoding it everywhere let `Mcp-Method: =?base64?dG9vbHMvY2FsbA==?=`
    # satisfy this server while a gateway filtering on `Mcp-Method` saw an opaque token -- the
    # fix for one MUST reopening the exact hole the other MUST closes.
    defp decodable?("mcp-name"), do: true
    defp decodable?("mcp-param-" <> _), do: true
    defp decodable?(_name), do: false

    defp decode_header_value(name, value) do
      with true <- decodable?(name),
           "=?base64?" <> rest <- value,
           [encoded, ""] <- String.split(rest, "?=", parts: 2),
           {:ok, decoded} <- Base.decode64(encoded),
           # Base.decode64/1 accepts non-canonical trailing bits, so `ZWNobw==`, `ZWNobx==`,
           # `ZWNoby==` and `ZWNobz==` all decode to "echo" -- four spellings of one value, and
           # a hop comparing bytes disagrees with a server comparing decoded values. Re-encoding
           # and requiring the round trip admits exactly one.
           ^encoded <- Base.encode64(decoded) do
        decoded
      else
        _ -> value
      end
    end

    # ONE SPELLING FOR THE HOOKS. The decode above runs when a header is compared with the
    # body, and that is after `authorize/1`, which has only the headers to decide on. Handed
    # them as sent, a hook that allowed or denied a tool by the string in `Mcp-Name` read
    # `=?base64?d2lwZQ==?=` for the tool this server went on to run as `wipe`: a deny rule
    # passed it. The same disagreement the comment above closes for `Mcp-Method`, left open
    # between this module and the host's own hook.
    #
    # The specification does not let a server refuse an encoding that was not needed (it can
    # be read as telling clients to encode always), so the encoded form stays accepted. What
    # changes is what the hooks are handed. Before `authorize/1` runs, each `Mcp-Name` and
    # `Mcp-Param-*` value is put in its one spelling: plain, when the decoded value can be a
    # plain header value; encoded, when it cannot. So a value has one string, whichever way
    # the client sent it, and a rule written on that string holds.
    #
    # The conn keeps holding header values a hop could carry: a decoded value with a control
    # character, a space at either end or a byte outside ASCII is never written into it, and
    # neither is one shaped like the sentinel, which would be decoded a second time below.
    #
    # WHICHEVER WAY THE CLIENT SENT IT covers the value sent raw, and the first version of
    # this did not: a value that cannot be a plain header value (`zürich`, a tab inside, the
    # empty value, text shaped like the sentinel that does not decode) was handed over raw
    # when it came raw and encoded when it came encoded. It is encoded here in both cases.
    # A value that is not UTF-8 does not get here: `check_header_text/1` has refused it.
    #
    # AN INTEGER HAS ONE SPELLING BECAUSE ONLY ONE IS SERVED. Until 1.0.2 an integer
    # parameter was compared with the body as a number (the specification's SHOULD: `42.0`
    # and `42` are equal), so `42.0`, `42.00` and `-0` were each a string of their own to a
    # hook for one value served. Putting them in decimal here needs to know which parameters
    # are integers, which is the tool's schema's to say, and the candidate for 1.0.2 asked
    # the host's catalog for it: a call into the host for a request `authorize/1` had not
    # yet seen, and a conversion of every digit string sent, at any length. Nothing here
    # asks the catalog or reads a number now. The hook is handed the header as sent, and
    # after the body is read a header for an integer must be that integer's decimal string
    # (`value_matches?/2`), which is what the specification has a client write: `42.0` is
    # refused. So for every request that is served, the hook read the one spelling.
    defp one_spelling(%{req_headers: headers} = conn),
      do: %{conn | req_headers: Enum.map(headers, &one_spelling_of/1)}

    defp one_spelling_of({name, value} = header) do
      if decodable?(name) do
        decoded = decode_header_value(name, value)

        if plain_header_value?(decoded),
          do: {name, decoded},
          else: {name, "=?base64?" <> Base.encode64(decoded) <> "?="}
      else
        header
      end
    end

    defp plain_header_value?("=?base64?" <> _), do: false

    defp plain_header_value?(<<first, _::binary>> = value) when first in 0x21..0x7E,
      do: printable?(value)

    defp plain_header_value?(_empty_or_leading_space), do: false

    # Printable ASCII to the end, and the last byte not a space.
    defp printable?(<<last>>), do: last in 0x21..0x7E
    defp printable?(<<c, rest::binary>>) when c in 0x20..0x7E, do: printable?(rest)
    defp printable?(_other), do: false

    defp value_matches?(header_value, body_value) when is_binary(body_value),
      do: header_value == body_value

    defp value_matches?(header_value, true), do: header_value == "true"
    defp value_matches?(header_value, false), do: header_value == "false"

    # "When validating integer parameter values, servers SHOULD compare the header value and
    # the body value numerically rather than as strings (e.g., `42.0` and `42` are considered
    # equal)." This module did, three ways, and each was a defect:
    #
    #   * through a float (`Float.parse(header) == body * 1.0`), which raises above 1.8e308
    #     (a 500 for a 310-character body) and is one float for two integers above 2^53 (a
    #     header naming a different integer than the body was served);
    #   * through a grammar wider than JSON's (`042` was served for 42);
    #   * exactly, through JSON's integer grammar and a fraction of zeros, which is correct
    #     as a comparison and leaves one value with as many header spellings as zeros: the
    #     hook that decides on the header (`authorize/1`) cannot be handed one of them
    #     without the tool's schema, which is the host's catalog, called before the hook.
    #
    # So the SHOULD is not followed, for a stated reason: the header of an integer is that
    # integer's decimal string and nothing else. It is the spelling the specification's Value
    # Encoding has a client write ("integer: Convert to decimal string representation (e.g.,
    # 42, -7)"), so a client that follows it is served; it is total and exact at every size;
    # and nothing is converted from a header, whose length is the client's.
    defp value_matches?(header_value, body_value) when is_integer(body_value),
      do: header_value == Integer.to_string(body_value)

    # `x-mcp-header` "MUST only be applied to parameters with primitive types (integer, string,
    # boolean)", so a map, a list, a float or a null body value cannot be a mirrored parameter
    # and cannot match any header. Returning false rather than interpolating the value is also
    # what keeps an attacker-chosen JSON value out of the refusal message.
    defp value_matches?(_header_value, _body_value), do: false

    defp all_match?(values, name, body_value) do
      values != [] and
        Enum.all?(values, &value_matches?(decode_header_value(name, &1), body_value))
    end

    defp check_headers(conn, message, opts) do
      id = message["id"]

      with :ok <- check_meta_position(message, id),
           :ok <- check_protocol_version(conn, message, id),
           :ok <- check_meta_fields(message, id),
           :ok <- check_method_header(conn, message, id),
           :ok <- check_name_header(conn, message, id),
           :ok <- check_param_headers(conn, message, id, opts) do
        {:ok, conn}
      else
        {:mismatch, status, payload} -> {:refused, conn, status, payload}
      end
    end

    # Notifications carry no id, and the revision says in terms that "header requirements for
    # notification POSTs are not defined by this revision". Requiring Mcp-Method on them would
    # be this transport inventing a rule and refusing conforming clients. The exemption is a
    # relaxation of a MUST, so it is pinned in both directions: a notification without the
    # header is served, and a notification WITH a lying header is still refused.
    defp check_method_header(conn, message, id) do
      cond do
        Map.has_key?(message, "id") -> check_named(conn, "mcp-method", message["method"], id)
        header_values(conn, "mcp-method") == [] -> :ok
        true -> check_named(conn, "mcp-method", message["method"], id)
      end
    end

    # "Mcp-Name | params.name or params.uri | tools/call, resources/read, prompts/get". All
    # three are served now; the check covered tools/call alone from the day it was the only
    # one, and a review lane found the other two answering 200 without the header.
    defp check_name_header(conn, %{"method" => "tools/call"} = message, id) do
      check_named(conn, "mcp-name", param(message, "name"), id)
    end

    defp check_name_header(conn, %{"method" => "prompts/get"} = message, id) do
      check_named(conn, "mcp-name", param(message, "name"), id)
    end

    defp check_name_header(conn, %{"method" => "resources/read"} = message, id) do
      check_named(conn, "mcp-name", param(message, "uri"), id)
    end

    defp check_name_header(_conn, _message, _id), do: :ok

    # `x-mcp-header` marks a tool parameter to be mirrored into `Mcp-Param-{Name}`. The
    # annotation carries the NAME PORTION of the header and points at a property path -- "a
    # chain of properties keys", which the spec permits to be nested -- so the mapping is
    # schema -> header, and cannot be recovered by lowercasing a header suffix into a top-level
    # argument key. Doing that refused conforming clients whose annotation name differed from
    # the property key, or was not all-lowercase, or was nested, with no recovery available to
    # a client that was already correct.
    #
    # Headers not named by the schema are ignored: "intermediate servers that do not recognize
    # an Mcp-Param-{Name} header MUST forward it and otherwise ignore it".
    defp check_param_headers(conn, message, id, opts) do
      case mirrored_params(message, opts) do
        {__MODULE__, :host_fault, kind, reason, stacktrace} ->
          Logger.error(BeamMCP.Fault.line(kind, reason, stacktrace))
          {:mismatch, 500, error(id, -32_603, "Internal error")}

        # A schema the specification forbids is the HOST's bug, and answering the caller 400 for
        # it was wrong in both halves: it named the wrong party, and it named them about a
        # header no caller could ever get right. Same answer as any other host fault -- 500,
        # nothing in the body, the diagnosis in the log where the party who can fix it looks.
        {__MODULE__, :invalid_annotation, tool, detail} ->
          Logger.error(fn -> invalid_annotation_message(tool, detail) end)
          {:mismatch, 500, error(id, -32_603, "Internal error")}

        params ->
          check_each_param(conn, message, id, params)
      end
    end

    defp check_each_param(conn, message, id, params) do
      params
      |> Enum.reduce_while(:ok, fn {name, path, _type}, :ok ->
        header = "mcp-param-" <> String.downcase(name)
        values = header_values(conn, header)
        body_value = value_at(arguments(message), path)

        cond do
          values == :invalid_bytes ->
            {:halt, param_error(id, name, "value is not valid UTF-8")}

          # "Parameter value is null" / "parameter not in arguments" -> "server MUST NOT expect
          # the header".
          is_nil(body_value) and values == [] ->
            {:cont, :ok}

          is_nil(body_value) ->
            {:halt, param_error(id, name, "was sent, but the body carries no such value")}

          # "Client omits header but value is in body | non-conforming client | server MUST
          # reject the request."
          values == [] ->
            {:halt, param_error(id, name, "is required: the body carries a value to mirror")}

          all_match?(values, header, body_value) ->
            {:cont, :ok}

          true ->
            {:halt, param_error(id, name, "does not match the corresponding request body value")}
        end
      end)
    end

    # One lookup, `BeamMCP.Catalog.fetch/2`, is what the core uses to decide whether a tool
    # is callable. The transport asks the same question of the same function: two lookups would
    # be two answers to "which tool does this name mean", which is the disagreement this whole
    # header mechanism exists to prevent.
    defp mirrored_params(%{"method" => "tools/call"} = message, opts) do
      with name when is_binary(name) <- param(message, "name"),
           catalog when not is_nil(catalog) <- opts.server_opts[:catalog],
           {:ok, entries} <- host_call(fn -> tool_annotations(catalog, name) end) do
        entries
      else
        # A host catalog that RAISES is not a catalog with no such tool, and collapsing the two
        # into [] would let a raising catalog silently disable header mirroring: the check
        # would pass because it inspected nothing. The fault is returned so the caller answers
        # it, rather than thrown, so the id stays available.
        #
        # Both fault shapes are matched by their own tag rather than by their SHAPE. An earlier
        # draft matched the invalid-annotation case as a bare non-empty list, and `params.name`
        # being a JSON array (caller-controlled) reaches this `else` as exactly that.
        {__MODULE__, :host_fault, _k, _r, _st} = fault -> fault
        {__MODULE__, :invalid_annotation, _tool, _detail} = invalid -> invalid
        _ -> []
      end
    end

    defp mirrored_params(_message, _opts), do: []

    # EVERYTHING THE HOST SUPPLIES IS READ INSIDE `host_call/1`, and the boundary is the whole
    # point of this function existing rather than the three steps sitting in the `with` above.
    #
    # `Catalog.fetch/2` was already wrapped; `spec.input_schema` and the schema walk were
    # not. So a host catalog that RAISED kept the request's id, and the same host catalog
    # returning MALFORMED DATA -- a map where a `%ToolSpec{}` was promised -- raised `KeyError`
    # one line later, escaped to `call/2`'s rescue and answered `id: null`. Measured in
    # slice 002's record `probe-fault-ids.txt` (internal):
    #
    #   host catalog RAISES (header validation)        500  -32603  id=4242
    #   host catalog returns a malformed spec          500  -32603  id=nil
    #
    # One host bug, two envelopes, decided by which line it landed on. The line is not the
    # boundary; the host is.
    #
    # `check_annotations/2` is inside too, and THAT HALF IS DEFENSIVE RATHER THAN
    # DEFECT-DRIVEN, said here because the first version of this comment claimed more than had
    # been measured. Its inputs are the annotation names, paths and types the host wrote, so it
    # belongs on the host's side of the boundary on principle -- but the mutant that leaves it
    # outside SURVIVES the suite: `Mc2` in slice 003's record `mutation-round3.txt` (internal),
    # 158 tests, 0 failures, twice, re-scored on the tree that ships rather than carried forward
    # from the round it was first run in. It survives because reaching a raise needs a
    # `properties` map whose KEY
    # has no `String.Chars` implementation AND a type offence or a name collision to make
    # `annotation_detail/1` interpolate it. No JSON-derived schema can produce that. It is
    # recorded as a survivor with this argument rather than pinned by a contrived test.
    #
    # `Catalog.fetch/2` returning anything but `{:ok, spec}` still falls through this
    # `with` unchanged, to the caller's `_ -> []`: a tool this catalog does not have mirrors
    # no parameters, which is not a fault.
    defp tool_annotations(catalog, name) do
      with {:ok, spec} <- Catalog.fetch(catalog, name),
           entries = annotations(spec.input_schema),
           :ok <- check_annotations(name, entries) do
        {:ok, entries}
      end
    end

    # ONE ENTRY PER ANNOTATED PROPERTY, and a list rather than a map keyed by the case-folded
    # name. The key was the defect: `Map.put` dropped a sibling annotated with the same name in
    # another case and `Map.merge` let a nested one overwrite an outer one, so a property could
    # be annotated, published to clients through `tools/list`, and never checked -- silently, and
    # with which of the two survived decided by map iteration order.
    #
    # A property path is unique by construction, so nothing here can be lost by another
    # property's name. The declared type travels with the entry because the validity of an
    # annotation is a property of the SCHEMA, and deriving it in a second walk would be two
    # answers to one question.
    #
    # The original spelling is carried so a refusal can name the header the client was told to
    # send; the case-folded form is derived at the point of comparison, where HTTP needs it.
    defp annotations(schema), do: annotations(schema, [])

    defp annotations(%{"properties" => properties}, path) when is_map(properties) do
      Enum.flat_map(properties, fn {key, subschema} ->
        here =
          case is_map(subschema) and subschema["x-mcp-header"] do
            name when is_binary(name) and name != "" ->
              [{name, path ++ [key], subschema["type"]}]

            _ ->
              []
          end

        # Recursion runs through `properties` and nothing else: the chain "MUST NOT pass
        # through items, oneOf, anyOf, allOf, not, if/then/else or $ref".
        here ++ annotations(subschema, path ++ [key])
      end)
    end

    defp annotations(_schema, _path), do: []

    # "The x-mcp-header annotation MUST only be applied to parameters with primitive types
    # (integer, string, boolean)." The catch-all in `value_matches?/2` assumed that MUST rather
    # than checking it, so an annotated `number`, `object` or `array` could never match any
    # header: omit the header and the request is refused as "required: the body carries a value
    # to mirror", supply one and it is refused as "does not match". The tool was advertised,
    # permanently uncallable, and the 400 blamed the caller for the host's schema. A host
    # annotating a `number` is the likely instance, because the spec names `integer` and JSON
    # Schema's neighbouring type is `number`.
    #
    # The vocabulary is this package's own: `BeamMCP.Schema.check_type/3` recognises exactly
    # "string", "integer", "number", "boolean", "object" and "array", and the transport
    # specification permits an annotation on three of them.
    #
    # A property with NO declared type is left alone rather than refused. It cannot be judged
    # from the schema, and judging it on the caller's VALUE instead would make a caller who
    # sends the wrong shape into a host fault: the wrong side of the trust boundary, which is
    # the mistake this check exists to stop making in the other direction.
    @annotatable_types ~w(string integer boolean)

    # TWO MUSTs, ONE DERIVATION. Both are decided from the schema and neither from the request,
    # so the verdict on a tool is the same whatever the caller sends -- which is the test in
    # CONVENTIONS.md: if a hostile caller can change what gets checked by changing what it
    # sends, the set was requested rather than derived.
    defp check_annotations(tool, entries) do
      with :ok <- check_annotation_types(tool, entries) do
        check_annotation_uniqueness(tool, entries)
      end
    end

    defp check_annotation_types(tool, entries) do
      case Enum.filter(entries, fn {_name, _path, type} ->
             not is_nil(type) and type not in @annotatable_types
           end) do
        [] ->
          :ok

        offences ->
          invalid(
            tool,
            "x-mcp-header MUST only be applied to parameters with primitive types (integer, " <>
              "string, boolean), and " <>
              Enum.map_join(offences, "; ", fn {name, path, type} ->
                "#{Enum.join(path, ".")} is #{inspect(type)} and carries x-mcp-header " <>
                  inspect(name)
              end)
          )
      end
    end

    # "x-mcp-header values MUST be case-insensitively unique." Enforcing two properties against
    # one header refuses a caller who wrote the header exactly as `tools/list` advertised it,
    # and enforcing one of them serves a weaker contract than was advertised. Neither is a
    # request this server can answer, so the tool is refused and the host is told which two
    # properties collide -- by their property paths, since the annotation names are by
    # definition the same word twice.
    defp check_annotation_uniqueness(tool, entries) do
      collisions =
        entries
        |> Enum.group_by(fn {name, _path, _type} -> String.downcase(name) end)
        |> Enum.filter(fn {_folded, group} -> length(group) > 1 end)

      case collisions do
        [] ->
          :ok

        groups ->
          invalid(
            tool,
            "x-mcp-header values MUST be case-insensitively unique, and " <>
              Enum.map_join(groups, "; ", &collision_detail/1)
          )
      end
    end

    defp collision_detail({folded, group}) do
      "#{inspect(folded)} is carried by " <> Enum.map_join(group, ", ", &annotation_detail/1)
    end

    defp annotation_detail({name, path, _type}) do
      "#{Enum.join(path, ".")} (#{inspect(name)})"
    end

    defp invalid(tool, detail), do: {__MODULE__, :invalid_annotation, tool, detail}

    defp invalid_annotation_message(tool, detail) do
      "beam_mcp: tool #{inspect(tool)} cannot be called: #{detail}. " <>
        "Every call to this tool is refused until the schema is corrected."
    end

    defp arguments(%{"params" => %{"arguments" => %{} = arguments}}), do: arguments
    defp arguments(_message), do: %{}

    defp value_at(value, []), do: value

    defp value_at(%{} = value, [key | rest]), do: value_at(Map.get(value, key), rest)

    defp value_at(_value, _path), do: nil

    defp param_error(id, name, complaint),
      do: {:mismatch, 400, header_error(id, "Mcp-Param-#{name} header #{complaint}")}

    defp check_named(conn, header_name, body_value, id) do
      values = header_values(conn, header_name)

      cond do
        values == :invalid_bytes ->
          {:mismatch, 400, header_error(id, "#{header_name} header value is not valid UTF-8")}

        values == [] ->
          {:mismatch, 400, header_error(id, "Missing #{header_name} header; it is required")}

        all_match?(values, header_name, body_value) ->
          :ok

        true ->
          {:mismatch, 400,
           header_error(
             id,
             "#{header_name} header does not match the corresponding request body value"
           )}
      end
    end

    # `params` is any JSON value once the body is an object. Reaching into a non-map raised in
    # `Access.get/3` -- the same defect as the `_meta` guard below, found by two lanes in code
    # written by the commit that added that guard.
    defp param(%{"params" => %{} = params}, key), do: params[key]
    defp param(_message, _key), do: nil

    defp check_protocol_version(conn, message, id) do
      values = header_values(conn, @protocol_header)

      case body_protocol_version(message) do
        _ when values == :invalid_bytes ->
          {:mismatch, 400,
           header_error(id, "#{@protocol_header} header value is not valid UTF-8")}

        # A body-shape fault, not a header one: the same -32602 the core gives on stdio.
        :invalid ->
          {:mismatch, 400, error(id, -32_602, "Invalid params: params._meta must be an object")}

        # The same for a version that is not a string. Until 1.0.2 a null one read as "the
        # body names none", passed the comparison below and was answered 200 with -32022 and
        # `"requested": null` by the core.
        :invalid_version ->
          {:mismatch, 400,
           error(
             id,
             -32_602,
             "Invalid params: params._meta #{@version_meta_key} must be a string"
           )}

        body_version ->
          compare_versions(values, body_version, id)
      end
    end

    # WHERE _meta LIVES: `params._meta` (`RequestParams`), the schema's one position. Until
    # 0.5.0 this transport read the message's top level and, when nothing was there, STAMPED
    # a top-level `_meta` from the header before dispatch -- which masked the position for
    # every HTTP consumer (measured: the spec's shape, the old shape and no `_meta` at all each
    # got a modern result over HTTP, while over stdio the spec's shape got a legacy-shaped one).
    # Nothing is stamped now: the header is matched to `params._meta`, and a body that lacks
    # what the schema requires is refused here with 400, before the core sees it.
    #
    # `params` and `_meta` are any JSON value once the body is an object, so a non-map one
    # must be refused rather than reached into.
    defp body_protocol_version(message) do
      case message["params"] do
        %{"_meta" => %{@version_meta_key => version}} when is_binary(version) -> version
        %{"_meta" => %{@version_meta_key => _not_a_string}} -> :invalid_version
        %{"_meta" => %{}} -> nil
        %{"_meta" => _other} -> :invalid
        _ -> nil
      end
    end

    # A top-level `_meta` is not a compatibility mode: present, the request is refused by
    # name whether or not `params._meta` is there too. Two accepted shapes would be
    # permanent, and the wrong one would quietly outlive the right one.
    defp check_meta_position(%{"_meta" => _}, id) do
      {:mismatch, 400,
       error(
         id,
         -32_602,
         "Invalid params: _meta belongs in params._meta (2026-07-28 RequestParams), not at " <>
           "the top level of the request"
       )}
    end

    defp check_meta_position(_message, _id), do: :ok

    # SEP-2575: a request missing a required `_meta` field is -32602 with 400. Requests only
    # -- `NotificationParams` makes a notification's `_meta` optional, and the revision leaves
    # notification POSTs' header requirements undefined; a notification is neither required
    # to carry one nor refused for it. A request that carries `params._meta` naming the
    # legacy revision is refused by the header comparison before this, so what reaches here
    # names 2026-07-28 or nothing.
    defp check_meta_fields(%{"id" => _} = message, id) do
      meta =
        case message["params"] do
          %{"_meta" => %{} = meta} -> meta
          _ -> %{}
        end

      cond do
        not Map.has_key?(meta, @version_meta_key) ->
          invalid_meta(
            id,
            "params._meta with io.modelcontextprotocol/protocolVersion is required on every request"
          )

        not Map.has_key?(meta, @capabilities_meta_key) ->
          invalid_meta(
            id,
            "params._meta lacks io.modelcontextprotocol/clientCapabilities, which 2026-07-28 requires on every request"
          )

        true ->
          :ok
      end
    end

    defp check_meta_fields(_notification, _id), do: :ok

    defp invalid_meta(id, message),
      do: {:mismatch, 400, error(id, -32_602, "Invalid params: " <> message)}

    defp compare_versions([], _body_version, id) do
      {:mismatch, 400,
       header_error(id, "Missing #{@protocol_header} header; it is required on every POST")}
    end

    # Two comparisons, and BOTH read every value. The second one is the only check on a body
    # that carries no `_meta`, and it was pinned by nothing: a mutant making it first-value-only
    # survived the suite that claimed one mutant per header read.
    defp compare_versions(values, body_version, id) do
      unsupported = Enum.reject(values, &(&1 == @modern_version))

      cond do
        not is_nil(body_version) and not all_match?(values, @protocol_header, body_version) ->
          {:mismatch, 400,
           header_error(id, "#{@protocol_header} header does not match the body value")}

        unsupported != [] ->
          {:mismatch, 400,
           %{
             "jsonrpc" => "2.0",
             "id" => id,
             "error" => %{
               "code" => -32_022,
               "message" => "Unsupported protocol version",
               "data" => %{
                 "supported" => [@modern_version],
                 # The schema says `requested` is a string: the version the client asked for.
                 # It is the first value actually REFUSED -- not `List.first/1` of everything
                 # sent: with two headers that could name a version in `supported`, a server
                 # contradicting itself. A request with several unsupported values is refused
                 # naming the first; the others are the same refusal.
                 "requested" => hd(unsupported)
               }
             }
           }}

        true ->
          :ok
      end
    end

    # -- handing off to the unchanged core ---------------------------------------------------

    # A crash in the host's dispatch is the failure mode this package is most exposed to: the
    # host's code runs inside our request path. `rescue` alone was not enough -- a lane showed
    # `throw` and `exit` still giving a bare empty 500, and `GenServer.call` timing out EXITS,
    # which is the shape a host that calls a backend hits first. `catch` covers all three.
    #
    # The response carries NO detail. The reason reaches the logger, where the host can see it;
    # an HTTP caller -- possibly unauthenticated, since authorize/1 is the host's and may
    # permit anyone -- learns only that the request failed.
    #
    # THE HOST'S CODE AND THE ADAPTER'S CALL ARE NOT UNDER ONE `try`. The answer is computed --
    # the core's `handle_message/2` (which runs the host's dispatch) and the encoding of what it
    # returned -- under the host-fault rescue, and only then sent, outside it. With both under
    # one `try`, the rescue had to let the adapter's tagged exception through, and a host that
    # threw that private tag itself could choose the wire status through it (a review lane's
    # probe: a forged throw answered a bare 400, no envelope). Here the host's code never runs
    # where a tag is passed on, so a forged one is just a host throw: -32603, with the id.
    defp dispatch(conn, message, opts) do
      case host_answer(message, opts) do
        {:answer, status, body} ->
          deliver(conn, status, body)

        {:fault, kind, reason, stacktrace} ->
          host_fault(conn, kind, reason, stacktrace, message["id"])
      end
    end

    defp host_answer(message, opts) do
      {status, body} = answer(message, opts)
      {:answer, status, body}
    rescue
      exception -> {:fault, :error, exception, __STACKTRACE__}
    catch
      kind, reason -> {:fault, kind, reason, __STACKTRACE__}
    end

    # NOT call/2's rule, and what separates them is WHOSE exception it is.
    #
    # call/2's rescue spans the transport's own machinery, where a :plug_status means the SERVER
    # is signalling -- Bandit raises Bandit.HTTPError with :request_timeout for a read timeout
    # and its pipeline turns that into a 408. This rescue spans the HOST's code, and an
    # exception out of a host tool carries no such authority however it happens to be annotated.
    #
    # Routing both through fault_response/4 let a host tool choose the HTTP status of a JSON-RPC
    # call and leave the envelope altogether: `raise Plug.BadRequestError` in a tool answered a
    # bare adapter 400 carrying no error object, on a path where the protocol requires one.
    # Every exception, throw and exit out of the host is therefore -32603 inside the envelope,
    # with the id this rescue is placed here to know. "Every" is load-bearing and was false when
    # it was first written: see host_call/1 above for the population and how it is derived.
    #
    # rescue and catch share this function rather than repeating it, because a second copy of a
    # rule is how the status-swallowing regression survived being fixed in the first one.
    # THE POPULATION OF HOST-SUPPLIED CODE, DERIVED RATHER THAN LISTED.
    #
    # Round 4 fixed the status rule on `dispatch/3` and the comment below claimed it covered
    # "every exception, throw and exit out of the host". Two round-5 lanes independently
    # derived the real population with one command --
    #
    #     grep -n 'authorize_fun\.(\|Catalog.fetch\|Server.handle_message' http.ex
    #
    # -- and found three sites, of which one was inside that rescue. A host `authorize/1` or
    # `catalog` raising `Plug.BadRequestError` still handed its HTTP status to the adapter
    # and dropped the envelope, on a path the docs above call possibly unauthenticated. One host
    # function raising one exception had two behaviours depending on which catalog lookup fired
    # first, which is the disagreement the single-lookup discipline exists to prevent.
    #
    # Two of those three go through here. The third, `Server.handle_message/2`, is covered by
    # `dispatch/3`'s own rescue instead, because that is where the request id is known.
    #
    # AN EARLIER VERSION OF THIS COMMENT SAID "every call OUT to host code goes through here,
    # and `grep -c host_call` is the check that the population is still complete." Both halves
    # were wrong, and two round-6 lanes said so: `Server.handle_message/2` is a bare call, and
    # the prescribed grep returns 5 because it counts this comment describing itself -- which is
    # a self-correction already recorded once in this slice's FINDINGS.md, repeated in the
    # commit that cited it. The check is the derivation grep above, run against the three names,
    # and reading where each lands. A count is not a check.
    #
    # The tuple is tagged with `__MODULE__` and is five elements wide because `authorize/1`'s
    # return contract is open: a host returning a bare `{:host_fault, _, _, _}` was read as an
    # internal fault and answered 500, where it had previously hit the `other` branch and been
    # refused 403 with a log naming the contract.
    # Every stacktrace this transport logs is rewritten to arities first: the top frame of a
    # function_clause carries the call's arguments, and here those are the whole Plug.Conn
    # (the Authorization header among its headers) and the raw body. Before 0.10.1 the hook,
    # catalog and catch-all sites logged the raw stacktrace; host_fault/5 alone did not.
    defp arities(stacktrace), do: BeamMCP.Stacktrace.arities(stacktrace)

    defp host_call(fun) do
      fun.()
    rescue
      exception -> {__MODULE__, :host_fault, :error, exception, arities(__STACKTRACE__)}
    catch
      kind, reason -> {__MODULE__, :host_fault, kind, reason, arities(__STACKTRACE__)}
    end

    # The frames with arities, never the caller's arguments: the BEAM puts a call's argument
    # list in the top frame of a BIF or function_clause error, and this line shipped it into
    # the host's log (measured, by a review lane). The same rewrite the telemetry event gets.
    defp host_fault(conn, kind, reason, stacktrace, id) do
      Logger.error(BeamMCP.Fault.line(kind, reason, stacktrace))
      send_json(conn, 500, error(id, -32_603, "Internal error"))
    end

    # `{status, encoded body | nil}` for the request: computed, never sent, here.
    defp answer(%{"method" => method} = message, _opts) when method in @not_methods_here do
      case message do
        %{"id" => id} ->
          {404, BeamMCP.JSON.encode!(error(id, -32_601, "#{@method_not_found} #{method}"))}

        _notification ->
          {202, nil}
      end
    end

    defp answer(message, opts) do
      # Nothing is stamped: `check_headers/3` has held the body's `params._meta` to the header
      # and to the schema, so the core reads the era from the message the client actually sent.
      # Through `opts.server` and no literal: a call naming BeamMCP.Server here would serve the
      # default whatever the host passed, and a census over the transports refuses one.
      case opts.server.handle_message(opts.server.new(opts.server_opts), message) do
        # A REQUEST IS ANSWERED. A message with an id and a method is one, and 202 with no
        # body is the answer to a notification. The core answers every request; a module
        # passed as `:server` that returns none for one has a fault, and its caller is told
        # so with the id rather than left waiting on an answer that is not coming. (A
        # message with an id and no method is refused for its headers before this.)
        {_state, nil} when is_map_key(message, "id") and is_map_key(message, "method") ->
          Logger.error(fn ->
            "beam_mcp: #{inspect(opts.server)}.handle_message/2 returned no response to a " <>
              "request; it is answered -32603"
          end)

          {500, BeamMCP.JSON.encode!(error(message["id"], -32_603, "Internal error"))}

        {_state, nil} ->
          {202, nil}

        {_state,
         %{"error" => %{"code" => -32_601, "message" => @method_not_found <> _}} =
             response} ->
          # An unimplemented METHOD is 404, not 200: a client's transport-fallback algorithm
          # reads the status, and answering 200 tells it the endpoint handled the request.
          #
          # Keyed on the method-not-found case, not on -32601, because the core raises that
          # same code for `Unknown tool: <name>` -- a `tools/call` naming a tool this server
          # does not have. That is a live endpoint answering a bad argument; 404 there told
          # the client the MCP endpoint itself was absent, and a conforming client responds
          # by abandoning the endpoint and falling back. One mistyped tool name would have
          # taken down the whole connection.
          #
          # The coupling to the core's wording is deliberate and pinned: a test asserts
          # `Server.handle_message/2` still prefixes this case with @method_not_found, so a
          # reword fails that test instead of silently turning every 404 back into a 200.
          {404, BeamMCP.JSON.encode!(response)}

        {_state, response} ->
          {200, BeamMCP.JSON.encode!(response)}
      end
    end

    defp deliver(conn, status, nil), do: send_empty(conn, status)
    defp deliver(conn, status, body), do: send_encoded(conn, status, body)

    # The encode stays OUTSIDE the adapter boundary: a payload this package cannot encode is
    # its own (or the host's) fault and is answered as one; only the send is the adapter's.
    defp send_json(conn, status, payload),
      do: send_encoded(conn, status, BeamMCP.JSON.encode!(payload))

    defp send_encoded(conn, status, encoded) do
      conn = put_resp_content_type(conn, "application/json")
      adapter(fn -> send_resp(conn, status, encoded) end)
    end

    defp send_empty(conn, status), do: adapter(fn -> send_resp(conn, status, "") end)

    defp http_protocol(conn), do: adapter(fn -> get_http_protocol(conn) end)

    # Refusing before the body is read leaves the connection with an unread remainder. Saying
    # so makes the refusal clean rather than leaving the adapter to drain a body this server
    # has already declined, or to drop the connection without telling the client. One caller,
    # `before_body/2`, which is the whole population -- see the derivation there.
    # Over HTTP/2 there is no connection to close under a refused request -- the stream ends
    # with the response -- and `connection: close` on an HTTP/2 response is a malformed one
    # (RFC 9113, 8.2.2): a client answered that way saw a stream reset in place of the 403
    # (a review lane's measurement). The header is HTTP/1's.
    defp close_after(conn) do
      case http_protocol(conn) do
        :"HTTP/2" -> conn
        _ -> put_resp_header(conn, "connection", "close")
      end
    end

    defp header_error(id, message) do
      %{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => -32_020, "message" => "Header mismatch: #{message}"}
      }
    end

    defp error(id, code, message) do
      %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
    end
  end
end
