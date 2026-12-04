# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Boundary.PackageReachTest do
  # boundary: the package's reach, read from what it compiled to
  # Every census over the text sees an act by its written name. This one reads the artefact:
  # `:xref` over the beams compiled from lib/, BIFs included, lists every module and function
  # the package calls. The lists below are the package's reach, pinned exactly. A new library, an
  # evaluator, a socket, a shell, a spawn to another node, a key store, an environment read --
  # whatever it is spelled -- is a call to a module or function not on the list, and fails here
  # until it is named. That is the boundary the other censuses can only approximate.
  use ExUnit.Case, async: true
  alias BeamMCP.Boundary

  # The modules called from lib/ that are not themselves compiled from lib/. `:"$M_EXPR"` is a
  # module known only at runtime -- the host's catalog, held to three callees elsewhere.
  @modules [
    :"$M_EXPR",
    Access,
    Application,
    ArgumentError,
    Base,
    Code,
    # A calendar value in a host's result or error is written as its ISO 8601 text
    # (Server.to_json_value/1, 1.0.1): `to_iso8601/1` on each, reading only the value.
    Date,
    DateTime,
    Enum,
    Exception,
    GenServer,
    IO,
    Jason,
    Kernel,
    Kernel.Utils,
    Keyword,
    List,
    Logger,
    Map,
    MapSet,
    NaiveDateTime,
    Plug.Conn,
    Plug.Exception,
    Process,
    Range,
    Regex,
    RuntimeError,
    Stream,
    String,
    String.Chars,
    Supervisor,
    System,
    Time,
    :application,
    :atomics,
    :beam_lib,
    # The template matcher's jump over a long value (Catalog.skip/4, 1.0.2): `match/2` for
    # the next byte a token waits for, `compile_pattern/1` for the bytes it looks for.
    :binary,
    :code,
    :crypto,
    :digraph,
    :elixir_erl_pass,
    :erlang,
    :ets,
    # The declared cache's lock (Surface.locked/4 and keep/3, 1.1.0): this node's lock, never
    # another's (the node list is `[node()]`).
    :global,
    :io,
    :io_lib,
    # The one reader of the wire's JSON from 1.0.2 (BeamMCP.JSON.decode/1); in stdlib from
    # OTP 27, below the floor (28).
    :json,
    :lists,
    :logger,
    :maps,
    # The declared cache (Surface.kept/2 and keep/3, 1.1.0): the package's one state between
    # requests, a graph and what it was built from, under keys headed by `Surface`.
    :persistent_term,
    # The schema's pattern check: a short string's pattern is compiled with a prefix that
    # makes it one try and run under a step limit, which `Regex` has no option for
    # (Schema.one_try/1, run_once/3, 1.0.2), and whether a pattern holds a verb or a
    # recursion is asked of the library by compiling it (Schema.compiles?/1). A pattern and
    # a string; no code, name or file is reached through it. On Elixir 1.20
    # the package's `Regex` calls are inlined to this module as well.
    :re,
    :telemetry,
    :trace,
    :unicode,
    :xref
  ]

  # The eight atoms that name a loadable module and occur in the compiled forms other than as
  # a call target: `-file`/`-compile` attributes and the compiler's own (`:file`, `:compile`,
  # `:elixir`), export lists (`:init`), a handler's message
  # tag (`:error_logger`), a tuple tag in the canonical encoder and in the reader that names a
  # repeated key (`:array`), and `Jason.OrderedObject`, the struct `BeamMCP.JSON`'s writer
  # builds to put each map's keys in sorted order; never called, and
  # `:standard_error`, the registered name of the VM's standard-error device, which the stdio
  # transport writes its reports to (standard output is the protocol's). (`:json` was on this
  # list as a local function's name until 1.0.2, when the package began to call the module.)
  @named_not_called [
    :array,
    :compile,
    :elixir,
    :error_logger,
    :file,
    :init,
    :standard_error,
    Jason.OrderedObject
  ]

  # The same collision, one OTP later: `:graph` -- a key in this package's maps (`%{graph: g}`,
  # Surface.call/2) -- is the name of a stdlib module from OTP 29 (`lib/stdlib/src/graph.erl`,
  # beside `digraph`; measured on the CI head leg, OTP 29 / Elixir 1.20). On OTP 27 and 28 it
  # names nothing and the census does not see it. So: named as data where the OTP makes it a
  # module's name, and not required where it does not. Nothing else is tolerated this way;
  # the next OTP's collision is added here by name, with its module cited.
  @named_on_newer_otp [:graph]

  # The functions called on the modules through which code, names, secrets, the operating
  # system, the file system, another process or another node could be reached. Operators on
  # :erlang are not listed; nothing is evaluated, loaded, applied, spawned to a node, read from
  # the environment or the disk, or decoded into atoms through them.
  @functions %{
    :erlang => [
      atom_to_binary: 1,
      # Arithmetic on the template matcher's states, which are small integers read as sets
      # of bits (Catalog.advance/5, 1.0.2); with `bor/2`, `bsl/2` and `bsr/2` below.
      band: 2,
      binary_to_atom: 1,
      binary_part: 3,
      bor: 2,
      bsl: 2,
      bsr: 2,
      byte_size: 1,
      # The declared build stops waiting on its keeper once the keeper has answered
      # (Declared.start_xref/0, 1.0.2); flushed, so no `:DOWN` is left in a host's mailbox.
      demonitor: 2,
      element: 2,
      error: 1,
      error: 3,
      # A pattern check's process ends with its answer as its reason, so the caller that
      # watches it reads one message whoever ended it (Schema.alone/1, Schema.answered/3,
      # Schema.watch/4 and Schema.stopped/2, 1.0.2). The process that exits is the one calling.
      exit: 1,
      # Two processes are ended by this package, each one it started itself: the `:xref`
      # server a declared build started, killed by its keeper when the process that asked for
      # the build has died (Declared.keep_xref/4, 1.0.2; the pid is the one `:xref.start/1`
      # returned), and a pattern match that has spent the work its string allows, killed by
      # its guard (Schema.stopped/2, 1.0.2; the pid is the one `spawn_link/1` returned).
      exit: 2,
      float_to_binary: 2,
      function_exported: 3,
      get_module_info: 2,
      hd: 1,
      integer_to_binary: 1,
      integer_to_binary: 2,
      iolist_to_binary: 1,
      is_map_key: 2,
      length: 1,
      make_ref: 0,
      map_get: 2,
      map_size: 1,
      max: 2,
      min: 2,
      monitor: 2,
      monotonic_time: 0,
      # The one node the declared cache's lock is taken on: this one (Surface, 1.1.0).
      node: 0,
      not: 1,
      phash2: 2,
      process_flag: 2,
      process_info: 2,
      raise: 3,
      rem: 2,
      self: 0,
      send: 2,
      spawn: 1,
      # A pattern match on a string over 256 bytes, linked to the guard that started it and
      # can stop it when it has spent its allowance (Schema.guarded/3, 1.0.2).
      spawn_link: 1,
      # The keeper of a declared build's `:xref` server (Declared.start_xref/0, 1.0.2), and a
      # pattern check: the one try of a short string, or the guard of a longer one's match
      # (Schema.alone/1 and Schema.guarded/3, 1.0.2). The caller watches it and is not linked
      # to it, because the runtime's library can end the process it runs in.
      spawn_monitor: 1,
      system_time: 0,
      # The adapter's own exception carried past this package's rescues to be re-raised as itself
      # (Transport.HTTP's adapter/1); a non-local return inside one process, reaching nothing.
      throw: 1,
      # A float with no fraction to the integer it equals, so 1.0 compares as 1 (Schema.json_form/1).
      trunc: 1,
      tuple_size: 1,
      # A tuple error reason to a JSON array (Server.to_json_value/1); reads nothing.
      tuple_to_list: 1
    ],
    :code => [get_object_code: 1],
    # The declared builder reads a beam's `Dbgi` chunk by path (`Declared.add_module/2`) to
    # classify a stripped beam itself, before xref: the same file `get_object_code/1` named.
    :beam_lib => [chunks: 2],
    Code => [ensure_compiled: 1, ensure_loaded?: 1],
    # The stdio transport puts standard I/O in byte mode before its first read, the one mode
    # in which binread/binwrite move the wire's bytes unchanged (Stdio.byte_exact!/0, 1.0.1).
    # Options on the devices this transport already owns; nothing is opened or read by it.
    :io => [setopts: 2],
    # `monotonic_time/1` is the HTTP transport's whole-body deadline clock; a clock, not the environment.
    System => [convert_time_unit: 3, monotonic_time: 1],
    # The tracer's one trace session: created with itself as the tracer, its call patterns
    # and process flags set inside it, destroyed in one call. `:trace.info/3` is not called:
    # the tracer never asks what it set, it only sets and destroys.
    :trace => [function: 4, process: 4, session_create: 3, session_destroy: 1],
    Application => [load: 1, spec: 2],
    :application => [get_application: 1],
    :crypto => [hash: 2],
    # The declared cache (1.1.0). A lock taken without waiting and released (`set_lock/3` with
    # no retries, `del_lock/2`) on this node only, and the slot registry's update under a lock
    # (`trans/3`); the store: read a kept graph, keep one. Nothing is erased by the package.
    :global => [del_lock: 2, set_lock: 3, trans: 3],
    :persistent_term => [get: 2, put: 2],
    :ets => [
      info: 2,
      lookup_element: 3,
      new: 2,
      select_replace: 2,
      tab2list: 1,
      update_counter: 4,
      whereis: 1
    ],
    :xref => [add_module: 2, q: 2, set_default: 2, start: 1, stop: 1],
    :io_lib => [char_list: 1],
    :logger => [error: 2],
    :digraph => [
      add_edge: 3,
      add_vertex: 2,
      delete: 1,
      get_short_path: 3,
      in_neighbours: 2,
      new: 1,
      out_neighbours: 2
    ],
    :atomics => [get: 2, new: 2, put: 3],
    # `list_handlers/1`: a restarting collector finds and detaches every handler an earlier
    # incarnation of its name left attached, each under its own id (Observed.init/1, 1.0.1).
    :telemetry => [attach_many: 4, detach: 1, execute: 3, list_handlers: 1],
    # One writer: BeamMCP.JSON.encode!/2 hands Jason sorted maps, so the wire's bytes do not
    # depend on a map's hash order (test/beam_mcp/wire_bytes_test.exs).
    # No reader: from 1.0.2 the wire is read by OTP's `:json`, below.
    # encode/2, not encode!/2: the writer raises the refusal itself, with the encoder's
    # quote of the refused bytes taken out of the message.
    Jason => [encode: 2],
    # The reader of every body (BeamMCP.JSON.decode/1). It builds binaries, numbers, lists and
    # maps from the bytes it is given and makes no atom from them.
    :json => [decode: 3],
    Logger => [__do_log__: 4, __should_log__: 2],
    # `get/2`: the collector reads back the handler id its incarnation attached under, from its
    # own dictionary (Observed.terminate/2, 1.0.1); the HTTP watchdog's `put`/`delete` likewise.
    Process => [delete: 1, get: 2, info: 2, put: 2, whereis: 1],
    GenServer => [format_report: 1, start: 3, start_link: 3, stop: 3],
    Supervisor => [child_spec: 2],
    # `get_http_protocol/1`: the transport's body read asks the adapter for one frame at a time
    # over HTTP/2 and puts `connection: close` on HTTP/1 responses only.
    Plug.Conn => [
      get_http_protocol: 1,
      get_req_header: 2,
      put_resp_content_type: 2,
      put_resp_header: 3,
      read_body: 2,
      send_resp: 3
    ],
    Plug.Exception => [status: 1],
    # `binread`/`binwrite` on standard I/O in latin1 mode, which moves bytes unchanged
    # (Stdio.byte_exact!/0). Through 1.0.2 OTP 27 also needed `read/2` and `write/2`.
    IO => [binread: 2, binwrite: 2]
  }

  # The one atom the package makes from a binary: the argument keys a tool declared in its
  # schema, in the one function that reads them.
  @atom_from_binary {{BeamMCP.Server, :declared_atoms, 1}, {:erlang, :binary_to_atom, 1}}

  setup_all do
    lib = Boundary.lib_modules()
    {edges, _unresolved} = Boundary.xref()
    %{lib: lib, edges: Enum.map(edges, &same_call/1)}
  end

  # One call, two spellings by compiler: `String.to_atom/1` is inlined to
  # `:erlang.binary_to_atom(b, :utf8)` by Elixir up to 1.17 and to `:erlang.binary_to_atom(b)`
  # by 1.18+ (measured on the CI floor leg of 1.0.2, OTP 27 / Elixir 1.17; from 1.1.0 every
  # supported compiler writes the /1 form, and the reading is kept for safety). The census is about what the
  # package can reach, and both spellings reach exactly the same thing, so the /2 form is read
  # as the /1 form here and the lists below carry one entry.
  defp same_call({from, {:erlang, :binary_to_atom, 2}}), do: {from, {:erlang, :binary_to_atom, 1}}
  defp same_call(edge), do: edge

  # A module a newer compiler calls directly where an older one calls its Elixir wrapper is
  # REQUIRED on the compiler that inlines it and REFUSED on the ones that do not. Until 1.0.2
  # `:re` was the one entry (`Regex` is inlined to it on Elixir 1.20); the schema now calls
  # `:re` itself on every compiler, so it is on the module list and nothing is listed here.
  # A module added here needs its own measured reason.
  @inlined_by_newer_compilers []

  test "the modules the package calls are exactly the listed ones", %{lib: lib, edges: edges} do
    called = for {_, {m, _, _}} <- edges, m not in lib, uniq: true, do: m

    for {inlined, {wrapper, from}} <- @inlined_by_newer_compilers do
      assert wrapper in called, "#{inspect(wrapper)} is not called at all"

      if Version.match?(System.version(), from),
        do:
          assert(
            inlined in called,
            "Elixir #{System.version()} should reach #{inspect(inlined)} for #{inspect(wrapper)}"
          ),
        else:
          refute(
            inlined in called,
            "#{inspect(inlined)} reached directly on Elixir #{System.version()}, which does not inline #{inspect(wrapper)}"
          )
    end

    called = called -- Keyword.keys(@inlined_by_newer_compilers)

    assert Enum.sort(called) == Enum.sort(@modules),
           "not on the list: #{inspect(Enum.sort(called -- @modules))}; on the list, not called: #{inspect(Enum.sort(@modules -- called))}"
  end

  test "on the modules that could reach code, names, secrets, the OS or another node, the functions called are exactly the listed ones",
       %{edges: edges} do
    diffs =
      for {module, listed} <- @functions,
          called =
            for({_, {^module, f, a}} <- edges, operator?(f) == false, uniq: true, do: {f, a}),
          Enum.sort(called) != Enum.sort(listed),
          do:
            "#{inspect(module)}: not on the list: #{inspect(Enum.sort(called -- listed))}; listed, not called: #{inspect(Enum.sort(listed -- called))}"

    assert diffs == [], Enum.join(diffs, "\n")
  end

  test "every atom in the compiled forms that names a module is a called module or one of the nine named as data",
       %{lib: lib, edges: edges} do
    called = for {_, {m, _, _}} <- edges, m not in lib, uniq: true, do: m
    named = Boundary.module_atoms()
    strays = named -- (called ++ @named_not_called ++ @named_on_newer_otp)
    unused = @named_not_called -- named

    # Each newer-OTP entry is named exactly where this VM loads it as a module: on OTP 29 the
    # census must see `:graph`, on 28 it must not -- so an entry that leaves the
    # package's maps, or one added without a module behind it, fails on the leg that can tell.
    not_a_module_here =
      Enum.reject(@named_on_newer_otp, &match?({:module, _}, Code.ensure_loaded(&1)))

    assert @named_on_newer_otp -- named == not_a_module_here,
           "newer-OTP names: not seen #{inspect(@named_on_newer_otp -- named)}, not a module on this OTP #{inspect(not_a_module_here)}"

    # And "newer" means newer than the floor: on the floor release (the CI matrix's lowest
    # leg) none of these may be a module, or the atom belongs on `@named_not_called` with
    # its own reason -- a one-VM check cannot tell a newer-OTP collision from an atom that
    # names a module everywhere; the floor leg can.
    if List.to_integer(:erlang.system_info(:otp_release)) == BeamMCP.MixProject.otp_floor() do
      assert not_a_module_here == @named_on_newer_otp,
             "on the floor OTP these are modules already, so they are not newer-OTP names: #{inspect(@named_on_newer_otp -- not_a_module_here)}"
    end

    assert strays == [] and unused == [],
           "modules named but neither called nor on the data list: #{inspect(Enum.sort(strays))}; listed as data, not named: #{inspect(unused)}"
  end

  # Every place the package starts a process, by the function it is written in, and what ends
  # the process. An `after` is not an end: it does not run in a process that is killed, and a
  # request process is killed when its client goes away. That left a watchdog per aborted
  # stream until 0.10.1 and an `:xref` server per aborted connectome read until 1.0.2. So a
  # process started here is watched by something that does not die with its starter, or is
  # one the host starts and owns; a new start site fails this test until it says which.
  @starters [:spawn, :spawn_link, :spawn_monitor, :spawn_opt, :spawn_request]
  @process_starts [
    # The keeper watches the build's caller and the server; the server is started by the
    # keeper, so nothing is ever started that is not already watched.
    {BeamMCP.Connectome.Declared, "start_xref/0", {:erlang, :spawn_monitor, 1}},
    {BeamMCP.Connectome.Declared, "start_xref/0", {:xref, :start, 1}},
    # The host's own child: linked to the supervisor the host puts it under.
    {BeamMCP.Connectome.Observed, "start_link/1", {GenServer, :start_link, 3}},
    # The one tracer, named, started on demand; it ends itself at its `max_duration_ms`, and
    # its companion ends the trace session if the tracer is killed.
    {BeamMCP.Connectome.Tracer, "start/1", {GenServer, :start, 3}},
    {BeamMCP.Connectome.Tracer, "spawn_companion/4", {:erlang, :spawn, 1}},
    # The HTTP/2 connection watchdog monitors the stream that armed it.
    {BeamMCP.Transport.HTTP, "arm_watchdog_on/2", {:erlang, :spawn, 1}},
    # One pattern check on a string over 256 bytes: a guard that watches the process that
    # asked for the check, and under it, linked, the match, which the guard kills past its
    # allowance of work. Neither outlives the check or the caller.
    {BeamMCP.Schema, "guarded/3", {:erlang, :spawn_monitor, 1}},
    {BeamMCP.Schema, "guarded/3", {:erlang, :spawn_link, 1}},
    # One pattern check on a string of 256 bytes or less: one try under a step limit, 32 for
    # each byte and 256 besides. It does not watch its starter (it could not act on what it
    # saw: it is inside the library until it ends) and ends by that count.
    {BeamMCP.Schema, "alone/1", {:erlang, :spawn_monitor, 1}}
  ]

  # Started bare, with no watch on the starter: bounded by a count of its own.
  @ends_by_its_own_count [{BeamMCP.Schema, "alone/1"}]

  test "every process the package starts is started in a listed place, and a bare spawn watches its starter or ends by a count of its own",
       %{edges: edges} do
    starts =
      for {{m, f, a}, {tm, tf, _} = to} <- edges,
          (tm == :erlang and tf in @starters) or
            (tm in [GenServer, Supervisor, Task, Agent, :gen_server, :proc_lib, :xref] and
               tf in [:start, :start_link, :start_child, :async, :spawn_link, :start_monitor]),
          do: {m, "#{f}/#{a}", to}

    assert Enum.sort(starts) == Enum.sort(@process_starts)

    # A spawned fun with no link has one way to learn its starter is gone: a monitor. xref
    # files a fun's calls under the function the fun is written in, so the check is that the
    # function which spawns also takes a monitor.
    for {m, where, {:erlang, spawn, 1}} <- @process_starts,
        spawn in [:spawn, :spawn_monitor],
        {m, where} not in @ends_by_its_own_count do
      monitors = for {{^m, f, a}, {:erlang, :monitor, 2}} <- edges, "#{f}/#{a}" == where, do: f
      assert monitors != [], "#{inspect(m)}.#{where} spawns a process and takes no monitor"
    end
  end

  test "the one atom made from a binary is made in Server.declared_atoms/1", %{edges: edges} do
    makers =
      for {_, {:erlang, f, _}} = e <- edges,
          f in [:binary_to_atom, :list_to_atom, :binary_to_existing_atom, :list_to_existing_atom],
          do: e

    assert makers == [@atom_from_binary],
           "atoms made from binaries:\n  " <> Enum.map_join(makers, "\n  ", &inspect/1)
  end

  defp operator?(f), do: not Regex.match?(~r/^[a-z_]/, Atom.to_string(f))
end
