# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ReadmeClaimsTest do
  @moduledoc """
  The README claims listed here are pinned to the sentences they quote.

  **The rule and this file disagree, and the rule is the one that stands.** `CONVENTIONS.md`
  says "Every behavioural claim in it is pinned by a test that runs." What this file delivers is
  narrower: every claim LISTED here is pinned to the sentence it quotes, and nothing enumerates
  the README's claims to prove each has a test.

  An earlier version of this moduledoc said the rule had been narrowed to match. It had not --
  `git log -S` finds the broad wording added once, in the commit that wrote it, and never
  changed -- so that sentence described a reconciliation that never happened and made this file
  look complete. The gap is real and is stated rather than legislated away: closing it means
  either a mechanism that derives the README's claim set, or an owner decision to narrow the
  rule.

  So this file catches a listed claim that **moves or disappears**. It does not catch a claim
  **added without a test**, nor one **contradicted by the prose around it** while the quoted
  fragment survives. Both gaps are demonstrated in `CONVENTIONS.md` rather than asserted.

  It is a separate file on purpose: a reader auditing the rule reads one file rather than
  grepping a suite, and a listed claim that loses its test loses it visibly.

  **Each test quotes the sentence it pins.** A claim whose quoted text no longer appears in the
  README is a claim that moved without its test, which is the failure the rule exists to catch.

  Written because a lane found the README recommending `{:beam_mcp, "~> 0.1"}` in the release
  that documents a wire break -- a requirement spanning both sides of it. That is a README
  claim about behaviour with nothing holding it, and it survived a version sweep because the
  stale string was not the version that changed.
  """
  use ExUnit.Case, async: true

  alias BeamMCP.Server
  alias BeamMCP.Transport.HTTP

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @vkey "io.modelcontextprotocol/protocolVersion"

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

  # Dispatch that reports back, so "reaches execution" is observed rather than inferred.
  defp state do
    me = self()

    Server.new(
      catalog: Catalog,
      dispatch: fn name, args, _opts ->
        send(me, {:dispatched, name})
        {:ok, args}
      end
    )
  end

  defp resp(msg), do: state() |> Server.handle_message(msg) |> elem(1)

  # A caller's "params" merge INTO the base params (the _meta must survive a tools/call's
  # name and arguments); everything else replaces.
  defp merge_params(base, extra) do
    {params, rest} = Map.pop(extra, "params", %{})
    base |> Map.merge(rest) |> Map.update!("params", &Map.merge(&1, params))
  end

  defp meta(method, version, extra \\ %{}) do
    merge_params(
      %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => method,
        "params" => %{
          "_meta" => %{@vkey => version, "io.modelcontextprotocol/clientCapabilities" => %{}}
        }
      },
      extra
    )
  end

  defp readme, do: File.read!(Path.join(__DIR__, "../../README.md"))

  # The claim text must still be in the README. A claim that moved without its test is the
  # thing the rule catches, so the quote is asserted rather than kept as a comment.
  defp claims(fragment) do
    assert readme() =~ fragment,
           "the README no longer contains the sentence this test pins:\n  #{fragment}\n" <>
             "Either the claim moved and this test must move with it, or the claim was " <>
             "deleted and so should this test. A test pinning a sentence nobody makes is " <>
             "worse than no test, because it reads as coverage."
  end

  describe "what the package ships" do
    test "the status is the 1.x promise, not a pre-1.0 caveat" do
      readme = readme()
      [status] = Regex.run(~r/^## Status\n(.*?)^## /ms, readme, capture: :all_but_first)

      refute readme =~ ~r/pre-1\.0|API may change/i
      assert status =~ "`1.x`, under semantic versioning"
      assert status =~ "Pin `~> 1.0`."
      assert status =~ "docs/api-stability.md"
    end

    test "CHANGELOG.md is in the Hex files list" do
      # The red for this was asked of a built tarball, which proves the change. It does not
      # guard it: CHANGELOG.md could leave `files:` again and nothing would fail. r2's point,
      # and it is the difference between demonstrating a fix and pinning it.
      files = Mix.Project.config()[:package][:files]

      # The split census holds the README to the modules compiled from lib/; that set is the
      # consumer's only while the whole of lib/ ships. A narrowed stanza would leave the census
      # green over modules a consumer never gets (a review lane's stated slip). `files:` names
      # globs (so the tarball's entry order is sorted, not a filesystem's -- see
      # docs/provenance.md), so the check is on what they expand to: every tracked file under
      # lib/ is in the expansion.
      shipped = Enum.flat_map(files, &Path.wildcard/1)
      {tracked, 0} = System.cmd("git", ["ls-files", "--", "lib"])
      lib = tracked |> String.split("\n", trim: true)
      assert lib != []

      assert lib -- shipped == [],
             "tracked under lib/ but not in the Hex files list: #{inspect(lib -- shipped)}"

      assert "CHANGELOG.md" in files,
             "the changelog is the only document explaining why a version changed, and " <>
               "without this it does not ship -- no release of this package before 0.2.1 " <>
               "contained it. Shipped files: #{inspect(files)}"
    end
  end

  describe "the dependency requirement the README hands a consumer" do
    test "it does not span the wire break this release documents" do
      requirement = "~> 1.0"
      claims("{:beam_mcp, \"#{requirement}\"}")

      version = Mix.Project.config()[:version]

      assert Version.match?(version, requirement),
             "the README's requirement must admit the version being shipped"

      refute Version.match?("0.10.1", requirement),
             "0.10.1 is on the far side of the breaks 0.11.0 documented: a dispatch that " <>
               "matched its third argument exactly, or a verifier that pins schema_version 3, " <>
               "carried across them by a routine deps.update would fail, or read the new bytes " <>
               "as malformed, which is what the minor bump was chosen to prevent."

      refute Version.match?("0.13.0", requirement),
             "0.13.0 is the last 0.x; 1.0.0 moved nothing from it, so a host on ~> 0.13.0 " <>
               "moves by raising the pin to ~> 1.0."

      refute Version.match?("0.12.1", requirement),
             "0.12.1 is two minors back; 0.13.0 refuses a declared property named __struct__, " <>
               "which no legitimate catalog uses, and moved no public entry, so a host on " <>
               "~> 0.12.0 moves by raising the pin alone."

      refute Version.match?("0.11.0", requirement),
             "0.11.0 is two minors back; 0.12.0 was a quiet minor that moved no public entry, so " <>
               "a host on ~> 0.11.0 moves by raising the pin alone."

      refute Version.match?("0.9.0", requirement),
             "0.9.0 is four minors back; 0.10.0 was a quiet minor that moved no public entry."

      refute Version.match?("0.8.0", requirement),
             "0.8.0 is five minors back; 0.9.0 added the :server seam and the scheme beside " <>
               "the signature and broke nothing."

      refute Version.match?("0.7.0", requirement),
             "0.7.0 is six minors back; 0.8.0 was a quiet minor that moved no public entry."

      refute Version.match?("0.6.0", requirement),
             "0.6.0 is seven minors back; 0.7.0 added the signer seam and broke nothing."

      refute Version.match?("0.5.0", requirement),
             "0.5.0 is on the far side of the break 0.6.0 documented in the exported " <>
               "bytes: a verifier that pins schema_version 2, or hashes without reading the " <>
               "algorithm member, carried across it by a routine deps.update would read every " <>
               "0.6.0 envelope as tampered, which is what the minor bump was chosen to prevent."

      refute Version.match?("0.4.0", requirement),
             "0.4.0 is on the far side of the breaks 0.5.0 documented: a client that " <>
               "put _meta beside method, or a catalog whose resources or prompts list held " <>
               "maps, carried across them by a routine deps.update would be refused by name, " <>
               "which is what the minor bump was chosen to prevent."

      refute Version.match?("0.3.1", requirement),
             "0.3.1 is on the far side of the catalog-contract break 0.4.0 documented: " <>
               "a host on ToolCatalog carried across it by a routine deps.update would fail " <>
               "at Server.new/1, which is what the minor bump was chosen to prevent."

      refute Version.match?("0.1.0", requirement),
             "0.1.0 is on the far side of the documented removal of resultType and _meta " <>
               "serverInfo from legacy-declared results. A requirement admitting both sides " <>
               "carries a consumer across that break on a routine deps.update, which is what " <>
               "the minor bump was chosen to prevent."

      # The half that makes this durable. The assertion above pins the break that already
      # happened; on its own it passes unchanged through the next one, which is precisely
      # what it exists to prevent. So derive the next break from the policy -- breaks are at
      # the minor position while this package is 0.x -- rather than naming a version, and the
      # test keeps meaning the same thing for as long as that policy holds -- see the guard below.
      %Version{major: major, minor: minor} = Version.parse!(version)
      next_break = "#{major}.#{minor + 1}.0"

      if major == 0 do
        refute Version.match?(next_break, requirement),
               "the README recommends a requirement admitting #{next_break}, which is the next " <>
                 "minor and therefore the next documented wire break. That is the defect a " <>
                 "reviewer found in `~> 0.1` during 0.2.0, reproduced one release forward. " <>
                 "Demonstrated before this assertion existed: with the version set to the next " <>
                 "minor, this file passed green -- see slice 001c's record `red.txt` (internal)."
      else
        # NOT an empty branch. An `if` whose else asserts nothing switches the test off rather
        # than switching policy, and a lane showed the consequence: at 1.0.0 with a README
        # recommending `>= 1.0.0` -- which admits 2.0.0 -- the suite went green and the test
        # named "it does not span the wire break" documented nothing, silently, on the day the
        # package reached 1.0. At 1.x a minor is compatible under semver, so the break moves to
        # the major; that is the assertion, and it is a real one.
        refute Version.match?("#{major + 1}.0.0", requirement),
               "at #{major}.x the documented break moves to the major version. The README " <>
                 "recommends a requirement admitting #{major + 1}.0.0."
      end

      # Guarded on major == 0 deliberately. The break-at-minor policy is a 0.x policy: under
      # semver proper a minor is a COMPATIBLE release, so at 1.x `~> 1.0` admitting 1.1.0 is
      # correct and refuting it would make this test demand a wrong requirement. An earlier
      # version of this assertion was unguarded, and the claim that it "keeps meaning the same
      # thing after every release" was false at 1.0.0 -- a lane demonstrated it rather than
      # arguing it. It keeps meaning the same thing for as long as the policy it encodes holds,
      # which is what an encoded policy can promise.
    end

    test "EVERY requirement the README offers excludes the next break" do
      # Derived, not blacklisted. The first version of this test refuted one literal spelling,
      # and a lane defeated it with three valid alternatives that never write that string --
      # `override: true` (the option list intervenes before the closing quote-brace), `>= 0.2.0`,
      # and `~>0.2` without the space -- all admitting the next minor, all green. That is a list
      # presented as a population, which is the defect this whole slice is about.
      #
      # So enumerate what the README actually offers and hold every one of them to the policy.
      # `[beam_mcp: "~> 0.2"]` is keyword-list sugar for `[{:beam_mcp, "~> 0.2"}]` -- the two
      # are the SAME Elixir term, so Mix cannot tell them apart, and a reader copying either
      # gets the same dependency. Both lanes evaded the first version of this scan with the
      # sugar, and with `{:"beam_mcp", …}` and `{:beam_mcp , …}`. A tuple-shaped pattern was a
      # narrower population than the thing it claimed to enumerate -- the same defect one level
      # down from the spelling blacklist it replaced.
      requirements =
        ~r/beam_mcp"?\s*[,:]\s*"([^"]+)"/
        |> Regex.scan(readme())
        |> Enum.map(fn [_full, req] -> req end)

      assert requirements != [], "the README must offer at least one dependency requirement"

      %Version{major: major, minor: minor} = Version.parse!(Mix.Project.config()[:version])

      for req <- requirements do
        # Widening the scan over prose means a captured string need not be a requirement at
        # all -- a JSON manifest line like `{ "beam_mcp": "^0.2.0" }` is caught by the same
        # pattern. Version.match?/2 would raise InvalidRequirementError with a stacktrace;
        # this turns that into a diagnosis. The red direction is safe either way, but a check
        # that crashes tells you less than one that says what it found.
        case Version.parse_requirement(req) do
          :error ->
            flunk(
              "the README offers `#{req}` where a version requirement is expected, and it is " <>
                "not a valid one. Either it is a requirement and it is malformed, or the scan " <>
                "matched something that is not a dependency at all -- the pattern reads prose, " <>
                "so both are possible and neither should pass silently."
            )

          {:ok, _} ->
            :ok
        end

        assert Version.match?(Mix.Project.config()[:version], req),
               "the README offers `#{req}`, which does not admit the version being shipped"

        if major == 0 do
          refute Version.match?("#{major}.#{minor + 1}.0", req),
                 "the README offers `#{req}`, which admits #{major}.#{minor + 1}.0 -- the next " <>
                   "minor, and therefore the next documented wire break while this package is " <>
                   "0.x. Every requirement the README hands a consumer must exclude it, not " <>
                   "just the one in the install snippet."
        else
          refute Version.match?("#{major + 1}.0.0", req),
                 "at 1.x and beyond a minor is a compatible release, so the break moves to the " <>
                   "major. The README offers `#{req}`, which admits #{major + 1}.0.0."
        end
      end
    end

    test "the paragraph explaining the tighter pin is still there" do
      # Acceptance criterion 4. The reasoning exists specifically so a future maintainer does
      # not tidy `~> 0.2.0` back to the Hex idiom, and a reason that can be deleted silently
      # does not survive the maintainer it was written for. A lane deleted the whole paragraph
      # and the suite stayed green.
      #
      # The reason changes with the policy it explains, so the claim follows `mix.exs`'s major,
      # as the requirement test above does, and neither branch is empty. At 0.x the paragraph
      # says why three numbers; from 1.0.0 the Hex idiom is the right pin, and the paragraph says
      # why `~> 1.0` and where it stops, so nobody loosens it to `>= 1.0.0`.
      %Version{major: major} = Version.parse!(Mix.Project.config()[:version])

      if major == 0 do
        claims("not the more usual")
        claims("would carry you across the next such break")
      else
        claims("changes incompatibly only in a major release")
        claims("compatible release and stops before `#{major + 1}.0.0`")
      end
    end
  end

  describe "the era table's ping and envelope rows" do
    test "ping is refused at 2026-07-28 and answered at 2025-11-25" do
      claims("| `ping` | removed from the revision, refused | answered |")

      assert resp(meta("ping", @modern))["error"]["code"] == -32_601
      assert resp(meta("ping", @legacy))["result"] == %{}
    end

    test "the result envelope follows the declared revision" do
      claims("| result envelope | `resultType` and `_meta` `serverInfo` |")

      modern = resp(meta("tools/list", @modern))["result"]
      assert modern["resultType"] == "complete"
      assert modern["_meta"]["io.modelcontextprotocol/serverInfo"]

      legacy = resp(meta("tools/list", @legacy))["result"]
      refute legacy["resultType"]
      refute legacy["_meta"]
    end
  end

  describe "the two exceptions the README names" do
    test "server/discover is the stdio era probe, answered bare, with the full DiscoverResult; initialize is legacy-shaped" do
      claims("**on stdio it is the era probe**")
      claims("is the `2026-07-28` `DiscoverResult` in full")

      discover = resp(meta("server/discover", @modern))["result"]
      assert discover["supportedVersions"], "server/discover is answered whatever _meta says"
      bare = resp(%{"jsonrpc" => "2.0", "id" => 9, "method" => "server/discover"})["result"]
      assert bare["supportedVersions"] == discover["supportedVersions"]

      for key <- ~w(supportedVersions capabilities resultType ttlMs cacheScope) do
        assert Map.has_key?(discover, key), "DiscoverResult requires #{key}"
      end

      assert discover["_meta"]["io.modelcontextprotocol/serverInfo"]["name"]

      init =
        resp(meta("initialize", @modern, %{"params" => %{"protocolVersion" => @legacy}}))[
          "result"
        ]

      assert init["protocolVersion"] == @legacy
      refute init["resultType"]
    end
  end

  describe "the session is tracked, not enforced" do
    test "every method is served bare, tools/call included, and tools/call reaches dispatch" do
      claims("every method it implements is served bare, `tools/call`")

      bare = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "echo", "arguments" => %{}}
      }

      r = resp(bare)

      assert r["result"]["isError"] == false,
             "no initialize, no _meta, no session -- and it executes. This is the package's " <>
               "stated contract, not an accident, and the README says refusing unestablished " <>
               "callers is the host's job. Pinned so that neither adding nor removing that " <>
               "refusal can happen silently."

      assert_receive {:dispatched, :echo}
    end

    test "nothing in lib/ reads the initialized? flag" do
      claims("Nothing in this package refuses a request because")

      readers =
        "lib"
        |> Path.join("**/*.ex")
        |> Path.wildcard()
        |> Enum.flat_map(fn f -> File.read!(f) |> String.split("\n") end)
        |> Enum.filter(&String.contains?(&1, "initialized?"))
        |> Enum.reject(fn line ->
          # the typespec entry and the struct field are declarations, not reads
          String.contains?(line, "initialized?:") or String.contains?(line, "| initialized?")
        end)

      assert readers == [],
             "the README says the session is tracked and never enforced. These lines look " <>
               "like reads of the flag, which would make that claim false:\n" <>
               Enum.join(readers, "\n")
    end
  end

  describe "methods available at both eras" do
    test "tools/call and shutdown are served under either declared revision" do
      claims("`tools/call`, `shutdown`, `exit` at both eras")

      for version <- [@modern, @legacy] do
        call =
          meta("tools/call", version, %{
            "params" => %{"name" => "echo", "arguments" => %{}}
          })

        assert resp(call)["result"]["isError"] == false, "tools/call at #{version}"
        assert_receive {:dispatched, :echo}

        assert Server.shutdown?(
                 state()
                 |> Server.handle_message(meta("shutdown", version))
                 |> elem(0)
               ),
               "shutdown at #{version}"
      end
    end

    test "2024-11-05 is not supported and gets -32022" do
      claims("**`2024-11-05` is not supported**")

      r = resp(meta("tools/list", "2024-11-05"))
      assert r["error"]["code"] == -32_022
      assert r["error"]["data"]["supported"] == [@modern, @legacy]
    end
  end

  describe "the BeamMCP.Catalog README claims" do
    test "the catalog contract's behavioural sentences are pinned to the sentences that state them" do
      # Fragments chosen to sit within one wrapped line, checked with grep against the file
      # first -- slice 007 lost three fragments to the README's hard wrap.
      claims("the host names what it offers")
      claims("An absent key is a malformed catalog, not an empty")
      claims("refuses it at startup rather than at the first request")
    end

    test "the refusal the README promises is the refusal the code performs" do
      # Held to the code, not only to itself. The README says an absent key is refused at
      # startup; this is that startup, and it is the sentence's only evidence.
      defmodule ReadmeMissingKey do
        def capabilities, do: %{tools: [], resources: []}
      end

      assert_raise ArgumentError, ~r/missing required key\(s\)/, fn ->
        BeamMCP.Server.new(catalog: ReadmeMissingKey)
      end
    end
  end

  describe "the :server README claims" do
    test "every behavioural sentence about the seam is pinned to the sentence that states it, and to the code" do
      # Fragments within one wrapped line, checked against the file first.
      claims("**Both transports take `:server`, a module above the core.**")
      claims("Pass nothing and nothing changes")

      claims(
        "the transport checks the exports at init, not the declaration, and raises naming them"
      )

      claims("carries no state and decides no authority")

      # Held to the code: the default IS BeamMCP.Server (a default-option request and one
      # naming the module explicitly answer alike), the exports are what is checked (a module
      # exporting the two names at the right arities passes without `@behaviour`), and the
      # refusal names them.
      body = fn conn -> Jason.decode!(conn.resp_body) end
      implicit = http_request([]) |> body.()
      explicit = http_request(server: BeamMCP.Server) |> body.()
      assert implicit == explicit
      assert implicit["result"]["content"] == [%{"type" => "text", "text" => "{}"}]

      defmodule ReadmeUndeclaredWrapper do
        def new(opts), do: BeamMCP.Server.new(opts)
        def handle_message(state, message), do: BeamMCP.Server.handle_message(state, message)
      end

      assert http_request(server: ReadmeUndeclaredWrapper) |> body.() == implicit

      error = assert_raise ArgumentError, fn -> http_request(server: Enum) end
      assert error.message =~ "new/1"
      assert error.message =~ "handle_message/2"

      # The behaviour is declared where the README says: on BeamMCP.Server, the three callbacks.
      assert Enum.sort(BeamMCP.Server.behaviour_info(:callbacks)) ==
               [handle_message: 2, new: 1, shutdown?: 1]
    end
  end

  describe "the :authorize_body README claims" do
    test "every behavioural sentence about the hook is pinned to the sentence that states it" do
      # FRAGMENTS ARE CHOSEN TO SIT WITHIN ONE WRAPPED LINE. The README is hard-wrapped, and
      # the first version of this test failed on three fragments that spanned a line break --
      # the hazard this file already carries one embedded newline for. Each of these was
      # checked against the file with grep before being written here.
      claims("position before the body read")
      claims("is called after the body is read and before it is decoded")
      claims("argument is the request body exactly as received")
      claims("the reason goes to the log, never to the caller")
      claims("A post-read refusal does not close the connection")
      claims("This Plug performs no cryptography.")
      claims("verifying is the host's work")
    end

    # The BEHAVIOUR behind these sentences is exercised in
    # `test/beam_mcp/transport/http_test.exs`, under ":authorize_body/2: the post-read hook,
    # and the bytes it is handed": the byte-identity of the body, the init-time arity refusal,
    # allow-versus-refuse, the opacity of the refusal, and the absence of `connection: close`.
    # It is not duplicated here. Reaching across for that module's catalog fixture would give
    # this file a second reason to break, and the claims above are pinned to sentences whose
    # code is pinned there.
  end

  describe "the HTTP transport's README claims" do
    test "the numbers in the resource section are pinned to the sentences that state them" do
      # A round-3 lane measured every number in this section and found three wrong. None of them
      # was pinned -- the section was added without a single entry here -- and the three wrong
      # ones were the two-line claims, the kind that look too small to need a test.
      claims("caps a single body at 1 MiB")
      claims("about 1.05 MiB while")
      # What a decode costs was not stated until 1.0.2, and the sentence that stood in its
      # place said the body's size. The figure is measured in threat_model_test.exs.
      claims("a heap of 49 MiB to decode")
      claims("a partial of exactly")
      claims("constant across six socket-buffer settings and four runs")
      claims("num_acceptors * num_connections")
      claims("1,638,400")
      # Once "inherits from the server -- 15,000 ms under Bandit"; a review lane read Bandit and
      # ThousandIsland and found no server option for the body read. Now the deadline is the
      # Plug's own option, and the README's number is the module's default.
      claims("`read_timeout:` (default 15,000 ms")
      assert HTTP.read_timeout_default() == 15_000
      claims("is answered `408` when it lapses")
      # The whole-body deadline is now this package's, read in pieces against one clock, and a
      # chunked body is refused before it: the README says both.
      claims("one whole-body deadline")
      claims("refused with `411` before the body is read")
      claims("It does not bound **headers**")
    end

    test "the 1 MiB cap is the number the code enforces" do
      # The sentence and the constant are pinned to each other: 1,048,576 in and 200 out,
      # 1,048,577 in and 413 out. A cap that drifts from its documented value fails here rather
      # than in a host's logs.
      assert readme() =~ "caps a single body at 1 MiB"

      # Sized so the ENCODED REQUEST is exactly at the cap and exactly one byte over it, since
      # the cap is on the body the transport reads, not on the padding inside it.
      overhead = byte_size(request_body(""))

      assert http_post_body(String.duplicate("x", 1_048_576 - overhead)).status == 200
      assert http_post_body(String.duplicate("x", 1_048_576 - overhead + 1)).status == 413
    end

    test "the claims round 5 added about the package's own shipping set are pinned too" do
      # CONVENTIONS.md: every behavioural claim in the README is pinned by a test that runs.
      # Round 5 added three claims and pinned one of them. A lane found the other two, which is
      # the rule working on the commit that cited it.

      # 1. The recompilation trap. The sentence is pinned; the mechanism it describes belongs to
      #    Mix and is exercised by a consumer project, not from in here.
      claims("mix deps.compile beam_mcp --force")
      claims("is evaluated once at compile time and is not a tracked compile-time dependency")

      # 2. "CONVENTIONS.md ... is not shipped in the package" -- a claim about `files:`, which is
      #    mechanically checkable, so it is checked rather than merely quoted. This is the
      #    pin-the-class-not-the-string argument: if CONVENTIONS.md were later added to the
      #    package, this fails rather than leaving the README asserting the opposite.
      claims("not shipped in the package and so is linked rather than named")

      # 3. Round 6 rewrote the opening sentence to name both transports -- a behavioural claim,
      #    added by the very commit that pinned the two above. Pinned now: the third round
      #    running in which this rule has caught the commit citing it.
      claims("two transports")
      claims("a stateless Streamable HTTP `Plug`")

      files = Mix.Project.config()[:package][:files]
      refute "CONVENTIONS.md" in files
      assert "CHANGELOG.md" in files, "the neighbouring claim that release notes DO ship"
    end

    test "arguments reach dispatch as atoms, as the README now says they do" do
      # Added in round 5. A release lane copied the README's catalog, wrote the obvious
      # `%{"place" => place}` clause in its dispatch, and got a silent no-match -- because keys
      # are atoms. The README said only "derived from the schema's properties", which is true and
      # does not tell a reader that. The claim is now explicit, so it is pinned.
      claims("reach\n`dispatch` as **atoms**")

      me = self()

      catalog = fn ->
        [
          %BeamMCP.ToolSpec{
            name: :get_weather,
            command_class: :observe,
            mode: :read_only,
            description: "Read the current weather for a place.",
            input_schema: %{
              "type" => "object",
              "properties" => %{"place" => %{"type" => "string"}},
              "required" => ["place"]
            }
          }
        ]
      end

      defmodule WeatherCatalog do
        @behaviour BeamMCP.Catalog
        @impl true
        def capabilities, do: %{tools: all_tools(), resources: [], prompts: []}

        defp all_tools do
          Process.get(:catalog_fun).()
        end
      end

      Process.put(:catalog_fun, catalog)

      state =
        BeamMCP.Server.new(
          catalog: WeatherCatalog,
          dispatch: fn _name, args, _opts ->
            send(me, {:dispatched, args})
            {:ok, args}
          end
        )

      BeamMCP.Server.handle_message(state, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "get_weather", "arguments" => %{"place" => "Oslo"}}
      })

      assert_receive {:dispatched, %{place: "Oslo"}}
      refute_receive {:dispatched, %{"place" => _}}, 20
    end

    test "the server-side read before a refusal is the cap itself, not a range" do
      # The README said this number was "between 1.02 MiB and 1.50 MiB across socket-buffer
      # settings", attributed to the client's send buffer. Two quantities were being stated as
      # one. What the SERVER reads is `read_body/2`'s partial, and it is the cap exactly, at
      # every buffer size and on every run. What the CLIENT gets onto the wire before the
      # refusal arrives is neither in that range nor a function of the buffer -- measured 1.125
      # to 7.438 MiB, varying run to run at a fixed size -- so the README no longer quotes it as
      # a package property and this test pins the half that is one.
      #
      # That range read "1.4 to 7.4 MiB" until a lane checked it against the archive this same
      # commit added, where five of the 24 rows fall below 1.4. Counts are quoted from output,
      # never typed -- and this one was typed while the README beside it was correct.
      #
      # Pinned mechanically rather than by sentence alone, because the previous two drafts of
      # this line were both wrong and both survived a reader.
      conn =
        :post
        |> Plug.Test.conn("/mcp", String.duplicate("x", 3 * 1_048_576))
        |> Plug.Conn.put_req_header("content-type", "application/json")

      assert {:more, partial, _conn} = Plug.Conn.read_body(conn, length: 1_048_576)
      assert byte_size(partial) == 1_048_576

      # WHAT THIS ASSERTION DOES AND DOES NOT COVER, corrected after two lanes read it.
      #
      # It measures `Plug.Adapters.Test.Conn`, whose `read_body/2` is a `:binary.part` of an
      # in-memory binary and never consults `:read_length` at all. The README's number came from
      # BANDIT, against a real listener. So if Bandit's `read_body/2` started rounding up to
      # `:read_length`, the README would become false and this assertion would still pass.
      #
      # It is kept because it is not vacuous -- mutating the adapter to overshoot `:length` by
      # one read fails it, and mutating `@max_body_bytes` fails the transport assertion below --
      # but it pins the cap, not the adapter contract. The claim's real evidence is
      # `tools/measure_body.exs` and its archive; closing the gap needs a Bandit-backed test,
      # which is named in the slice record rather than implied here.
      assert readme() =~ "a partial of exactly"

      # And the documented number is the one the transport refuses on, so the sentence cannot
      # drift from @max_body_bytes without a failure here.
      conn = http_post_body(String.duplicate("x", 2 * 1_048_576))
      assert conn.status == 413
      assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "1048576"
    end

    test "the implements/does-not-implement list matches what the transport does" do
      claims("=?base64?…?=` header values")
      claims("`Mcp-Param-{Name}`")
      claims("`404` with `-32601`")
      claims("no sessions, no `Mcp-Session-Id`, no SSE resumability")

      # The claim that the handshake is not implemented is the one a lane caught being false:
      # `initialize` returned 200 with the LEGACY protocol version while this sentence stood.
      assert readme() =~ "the `initialize` /"
      assert readme() =~ "refused** here rather than merely absent"

      # The core is dual-era and still serves these on stdio -- that is the README's point, and
      # the reason the refusal lives in the transport. Asserted so the sentence explaining the
      # split is pinned to a core that actually still answers them.
      state = Server.new(catalog: Catalog, dispatch: fn _, a, _ -> {:ok, a} end)

      {_state, initialize} =
        Server.handle_message(state, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize"
        })

      assert initialize["result"]["protocolVersion"] == @legacy
    end

    test "the authorize/1 body limitation is stated with its measured failure mode" do
      claims("body-signature\nauthentication is not possible in `authorize/1`")
      claims("119 bytes `200`, 16 KiB and 200 KiB both `408`")

      # `claims("open design question")` stood here and is REPLACED, not deleted. Slice 007
      # settled that question -- `authorize/1` keeps its position and `:authorize_body` sits
      # beside it -- so the README no longer poses it. This file's own rule is that a claim
      # which moves takes its test with it; a test pinning a sentence nobody makes any more
      # reads as coverage while guarding nothing.
      claims("That design question is settled, and not by changing `authorize/1`.")

      # And the limitation above is still TRUE of `authorize/1` itself, which is why the first
      # two fragments are untouched: the hook did not widen `authorize/1`, it sits beside it.
    end

    test "a forbidden x-mcp-header annotation is the host's fault, as the README now says" do
      # Slice 003 (a) and (b). QUOTED AND EXERCISED, not quoted alone: a quote-only pin catches
      # a sentence that moves and misses a sentence that becomes false, which is the gap this
      # file's own moduledoc records. So the sentence is held to the code as well as to itself.
      claims("is the host's fault, not the caller's")
      claims("`500` with `-32603`")
      claims("until the schema is corrected")

      defmodule ForbiddenAnnotationCatalog do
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
              input_schema: %{
                "type" => "object",
                # `number` is the likely host mistake, because the revision names `integer`
                # and JSON Schema's neighbouring type is `number`.
                "properties" => %{"ratio" => %{"type" => "number", "x-mcp-header" => "Ratio"}},
                "additionalProperties" => true
              }
            }
          ]
        end
      end

      conn = http_request(catalog: ForbiddenAnnotationCatalog)

      assert conn.status == 500
      assert Jason.decode!(conn.resp_body)["error"]["code"] == -32_603
      assert Jason.decode!(conn.resp_body)["error"]["message"] == "Internal error"

      # "nothing about it reaches the caller" is the half a status check would miss.
      refute conn.resp_body =~ "Ratio"
      refute conn.resp_body =~ "ratio"
      refute conn.resp_body =~ "number"
    end

    test "a refusal before the body read ends the connection, as the README now says" do
      # Slice 003 (d). The deep pinning is BY EFFECT against a live Bandit listener, in
      # `test/beam_mcp/transport/http_bandit_test.exs`. What is held here is that the README's
      # sentences are still true of the code -- both of them, including the second, which is
      # what stops the claim being satisfied by a server that closes on everything.
      claims("ends the connection, and says so")
      claims("so each carries `connection: close`")
      claims("keeps the connection, because by then there is nothing left to drain")

      # BEFORE the read: an Origin this host's allow list refuses.
      refused =
        http_request(
          [allowed_origins: ["https://good.example"]],
          [{"origin", "https://evil.example"}]
        )

      assert refused.status == 403
      assert Plug.Conn.get_resp_header(refused, "connection") == ["close"]

      # AFTER the read: a parse error. The body is read by then, so the connection stands.
      parse_error = http_request([], [], "{not json")

      assert parse_error.status == 400
      assert Plug.Conn.get_resp_header(parse_error, "connection") == []
    end
  end

  describe "the conformance README claims" do
    test "the two rows are the ones the README states, the suite version is the script's pin, and every baseline entry carries a reason word" do
      claims("| `2026-07-28` | **16 / 37** | **5 / 6**")
      claims("| `2025-11-25` over HTTP | **0 / 30** | 0 / 5 |")
      claims("both ship together or neither does")
      claims("21 of 30 checks pass, 5 are skipped")
      changelog = File.read!(Path.join(__DIR__, "../../CHANGELOG.md"))

      # The conformance entry keeps the row it measured; the resources entry above it states
      # the row after the five resource scenarios moved.
      assert changelog =~ "`2026-07-28` 7 / 37 and 5 / 6; `2025-11-25` over HTTP 0 / 30",
             "the CHANGELOG's numbers moved"

      assert changelog =~ "the\n  `2026-07-28` suite row is 12 / 37",
             "the resources entry's row moved"

      assert changelog =~ "the\n  `2026-07-28` suite row is 16 / 37",
             "the prompts entry's row moved"

      claims("the HTTP transport\nserves `2026-07-28` only, and `2025-11-25` lives on stdio")

      root = Path.join(__DIR__, "../..")
      script = File.read!(Path.join(root, "tools/conformance.sh"))
      [_, pinned] = Regex.run(~r/SUITE="@modelcontextprotocol\/conformance@([^"]+)"/, script)
      claims("`@modelcontextprotocol/conformance`\n**#{pinned}**")

      words = ~w(deliberately-out decided-not-built not-implemented harness design)

      for rev <- ~w(2026-07-28 2025-11-25) do
        for line <-
              File.read!(Path.join(root, "conformance/baseline-#{rev}.yml")) |> String.split("\n"),
            String.starts_with?(line, "  - ") do
          assert Enum.any?(words, &String.contains?(line, "# " <> &1)),
                 "#{rev}: no reason word on: #{line}"
        end
      end
    end
  end

  describe "the connectome README claims" do
    # Each quotes its sentence and exercises the claim, on the same fixtures the Livebook's
    # exports are built from -- so the README, the exports and the code are held together.
    alias BeamMCP.Connectome.Observed
    alias BeamMCP.Fixture.Livebook, as: Fixture

    test "the package writes only :unset into the sign slot, on both graphs" do
      claims("the package writes only `:unset`")
      claims("It populates no sign")

      %{"fx.declared.json" => declared, "fx.observed.json" => observed} = Fixture.exports()

      for bytes <- [declared, observed], edge <- Jason.decode!(bytes)["edges"] do
        assert edge["sign"] == "unset"
      end
    end

    # The catalog's `echo` declares `k`: a tool with no schema has undeclared keys dropped
    # before dispatch, so a marker sent to it never reaches the span and the assertion below
    # holds nothing. The dispatch is made to report what it saw, and the marker must have
    # arrived there before its absence from the graph means anything.
    test "the observed graph carries edge identity only, never a payload byte" do
      claims("never a payload byte")
      marker = "README-MARKER-#{System.unique_integer([:positive])}"
      name = :"#{__MODULE__}.c#{System.unique_integer([:positive])}"
      _ = start_supervised!({Observed, name: name})
      test = self()

      state =
        Server.new(
          dispatch: fn _, args, _ ->
            send(test, {:dispatched, args})
            {:ok, %{}}
          end,
          catalog: BeamMCP.Fixture.ObservedCatalog,
          server_name: "readme"
        )

      {_, %{"result" => _}} =
        Server.handle_message(state, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "echo", "arguments" => %{"k" => marker}}
        })

      assert_receive {:dispatched, args}
      assert inspect(args) =~ marker

      {:ok, graph} = Observed.snapshot(name)
      assert graph.edges != []
      refute inspect(graph, limit: :infinity, printable_limit: :infinity) =~ marker
    end

    test "the collector's per-call cost is gated at 1.5 us, in the script the gate runs" do
      claims("measured and gated at 1.5 µs per")
      claims("the owner's ceiling, set 2026-09-14")
      bench = File.read!(Path.join(__DIR__, "../../bench/overhead.exs"))
      assert bench =~ ~r/^threshold_us = 1\.5$/m
      assert bench =~ "NOT A PERFORMANCE PROMISE"
    end

    test "every edge of either graph lands in exactly one of four classes" do
      claims("puts every edge of either graph in exactly")
      claims("one of four classes")
      diff = Jason.decode!(Fixture.exports()["fx.diff.json"])

      assert Map.keys(diff["classes"]) |> Enum.sort() ==
               ~w(changed_sign declared_and_observed declared_never_observed observed_but_undeclared)

      %{"fx.declared.json" => d, "fx.observed.json" => o} = Fixture.exports()
      label = &{&1["from"], &1["to"], &1["kind"]}

      union =
        Enum.uniq(
          Enum.map(Jason.decode!(d)["edges"], label) ++ Enum.map(Jason.decode!(o)["edges"], label)
        )

      classified = diff["classes"] |> Map.values() |> List.flatten() |> Enum.map(label)
      assert Enum.sort(classified) == Enum.sort(union)
      assert length(classified) == length(Enum.uniq(classified))
    end

    test "the Livebook installs Kino and a JSON decoder and no beam_mcp" do
      claims("it installs Kino")
      claims("and a JSON decoder and no `beam_mcp`")
      notebook = File.read!(Path.join(__DIR__, "../../livebooks/connectome.livemd"))
      [_, setup | _] = String.split(notebook, "```elixir\n")
      [setup, _] = String.split(setup, "```", parts: 2)
      assert setup =~ ":kino" and setup =~ ":jason"
      refute setup =~ "beam_mcp"
    end

    test "deliberately out: no line under lib/ names a receipt, an approval, a risk tier or egress" do
      claims("risk tiers, approvals, receipts and egress")
      claims("no line under `lib/` names a receipt, an approval, a risk tier or egress")

      {out, code} =
        System.cmd(
          "git",
          [
            "grep",
            "-n",
            "-i",
            "-w",
            "-E",
            "receipts?|approvals?|risk tiers?|egress",
            "--",
            "lib/"
          ],
          cd: Path.join(__DIR__, "../.."),
          stderr_to_stdout: true
        )

      # git grep exits 1 when nothing matches, which is the result this test wants.
      assert code == 1, "named under lib/:\n" <> out
    end
  end

  defp request_body(payload) do
    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{
        "name" => "echo",
        "arguments" => %{"pad" => payload},
        "_meta" => %{@vkey => @modern, "io.modelcontextprotocol/clientCapabilities" => %{}}
      }
    })
  end

  defp http_post_body(payload) do
    body = request_body(payload)

    :post
    |> Plug.Test.conn("/mcp", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("mcp-protocol-version", @modern)
    |> Plug.Conn.put_req_header("mcp-method", "tools/call")
    |> Plug.Conn.put_req_header("mcp-name", "echo")
    |> HTTP.call(
      HTTP.init(
        catalog: Catalog,
        dispatch: fn _n, a, _o -> {:ok, a} end,
        authorize: fn _conn -> :ok end,
        allowed_origins: :any
      )
    )
  end

  # A `tools/call` POST with the option set, the extra headers and the raw body a test needs.
  # `http_post_body/1` above is the size-sweep form and is left alone: it varies one thing and
  # is quoted by the cap tests, so folding it into this would make those read worse.
  defp http_request(opts_extra, extra_headers \\ [], raw_body \\ nil) do
    headers =
      [
        {"content-type", "application/json"},
        {"mcp-protocol-version", @modern},
        {"mcp-method", "tools/call"},
        {"mcp-name", "echo"}
      ] ++ extra_headers

    conn =
      Enum.reduce(headers, Plug.Test.conn(:post, "/mcp", raw_body || request_body("")), fn
        {key, value}, acc -> Plug.Conn.put_req_header(acc, key, value)
      end)

    opts =
      Keyword.merge(
        [
          catalog: Catalog,
          dispatch: fn _n, a, _o -> {:ok, a} end,
          authorize: fn _conn -> :ok end,
          allowed_origins: :any
        ],
        opts_extra
      )

    HTTP.call(conn, HTTP.init(opts))
  end

  describe "the dispatch callback's third argument" do
    defmodule ContextCatalog do
      @moduledoc false
      def capabilities do
        %{
          tools: [
            %BeamMCP.ToolSpec{
              name: :probe,
              command_class: :observe,
              mode: :read_only,
              description: "Reports its third argument."
            }
          ],
          resources: [],
          prompts: []
        }
      end
    end

    test "is the host's dispatch_opts plus :mcp, whose meta is params._meta as sent" do
      assert readme() |> String.replace(~r/\s+/u, " ") =~
               "The third argument is the host's own `dispatch_opts` plus one reserved key, `:mcp`"

      parent = self()

      state =
        BeamMCP.Server.new(
          catalog: ContextCatalog,
          dispatch: fn _, _, opts -> send(parent, {:opts, opts}) && {:ok, %{}} end,
          dispatch_opts: [mine: 1]
        )

      meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{},
        "com.example/x" => 1
      }

      BeamMCP.Server.handle_message(state, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "probe", "arguments" => %{}, "_meta" => meta}
      })

      assert_receive {:opts, [mine: 1, mcp: %{meta: ^meta, protocol_version: "2026-07-28"}]}
    end
  end
end
