# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.PatternDialectTest do
  # How a schema's `pattern` is read: ECMA-262's way by default (BeamMCP.Schema.ECMA parses
  # it by ECMA-262's grammar with the `u` flag and writes it out for the runtime's library),
  # or 1.0.2's way under `pattern_dialect: :pcre`.
  use ExUnit.Case, async: true

  alias BeamMCP.Schema

  @fixture "test/fixtures/pattern_dialect/ecma_node22.json"

  defp schema(pattern),
    do: %{
      "type" => "object",
      "properties" => %{"s" => %{"type" => "string", "pattern" => pattern}}
    }

  defp reads?(pattern, opts \\ []), do: Schema.check_schema(schema(pattern), opts) == :ok

  defp matches?(pattern, string, opts \\ []),
    do: Schema.validate(%{"s" => string}, schema(pattern), opts) == :ok

  # node's own answers, recorded (the engine is named in the file): for each pattern, whether
  # `new RegExp(pattern, "u")` compiles, and whether it matches each string. The patterns are
  # the grammar's edge cases and the first 300 of a generated set whose strings carry every
  # white space and line terminator either dialect names. The default must give node's answer
  # for every pair, but for the refusals named in the next test.
  @refused_on_purpose [
    "a{99999999}",
    "x{0,65536}",
    "(?<=a+)b",
    "(?:(a)|b)+\\1",
    "(a\\1)",
    "(?<=(a))b\\1",
    "\\p{scx=Common}",
    "\\p{Bidi_M}",
    "\\p{CWKCF}"
  ]

  test "the default reads every recorded pattern as node does, string by string" do
    %{"sets" => sets} = @fixture |> File.read!() |> JSON.decode!()

    for %{"name" => name, "strings" => strings, "cases" => cases} <- sets,
        %{"p" => p, "compiles" => compiles, "m" => m} <- cases,
        p not in @refused_on_purpose do
      assert reads?(p) == compiles, "#{name}: #{inspect(p)} compiles in node: #{compiles}"

      if compiles do
        expected = for <<bit <- m>>, do: bit == ?1
        got = Enum.map(strings, &matches?(p, &1))

        for {s, want, have} <- Enum.zip([strings, expected, got]), want != have do
          flunk("#{name}: #{inspect(p)} on #{inspect(s)}: node #{want}, here #{have}")
        end
      end
    end

    # And the refusals are of patterns node reads: each is a decision, not a parse.
    recorded = for %{"cases" => cases} <- sets, %{"p" => p, "compiles" => true} <- cases, do: p
    assert Enum.all?(@refused_on_purpose, &(&1 in recorded))
  end

  # Each class measured against node (ECMA-262 says true where the library, given the nearest
  # written-out form, says no match): refused rather than read otherwise.
  test "a pattern ECMA-262 reads and the library would read otherwise is refused, by its reason" do
    for {pattern, said} <- [
          {"^(?:(a)|b)+\\1$", "a back-reference to a group inside a repeated atom"},
          {"^(a\\1)+$", "a back-reference inside the group it names"},
          {"^.*(?<=(a{0,2})(a{0,2}))b\\2$", "a back-reference into or inside a lookbehind"},
          {"(?<=\\1(a))b", "a back-reference into or inside a lookbehind"},
          {"a{70000}", "a count above 65,535"},
          {"\\p{Bidi_Mirrored}", "its set is not ECMA-262's"},
          {"\\P{scx=Inherited}", "its set is not ECMA-262's"},
          {"[\\p{Changes_When_NFKC_Casefolded}]", "this runtime's library does not have it"}
        ] do
      assert {:error, reason} = Schema.check_schema(schema(pattern))
      assert reason =~ "pattern is not read as ECMA-262 reads it: ", pattern
      assert reason =~ said, reason
    end

    assert {:error, reason} = Schema.check_schema(schema("(?<=a+)b"))

    assert reason =~
             "pattern cannot be compiled by this runtime's regular-expression library: "
  end

  test "a construct ECMA-262 does not have is refused by name, with where it stands" do
    for {pattern, said} <- [
          {"(?>a)", "an atomic group `(?>`"},
          {"a*+", "a possessive quantifier"},
          {"(?i)a", "inline options `(?i`"},
          {"(*UTF)a", "a verb or option `(*...)`"},
          {"(?R)", "a recursion or subroutine call"},
          {"(?P<n>a)", "a group in Python's spelling"},
          {"(?#c)a", "a comment `(?#`"},
          {"(?|a)", "a branch reset"},
          {"(?(1)a|b)", "a conditional group"},
          {"\\Qa.b\\E", "a quotation `\\Q`"},
          {"\\X", "an escape `\\X`"},
          {"\\h", "an escape `\\h`"},
          {"\\A", "an escape `\\A`"},
          {"\\x{41}", "a `\\x` without two hexadecimal digits"},
          {"\\101", "a back-reference to group 101"},
          {"\\pL", "a property `\\p` without braces"},
          {"\\p{Greek}", "which ECMA-262 does not name"},
          {"[[:alpha:]]", "a POSIX class"},
          {"a{,3}", "a `{` that begins no count"},
          {"]", "a `]` that closes no class"},
          {"(?<=a)?", "a quantifier after a lookahead or lookbehind"},
          {"\\-", "an escape `\\-`"}
        ] do
      assert {:error, reason} = Schema.check_schema(schema(pattern))
      assert reason =~ said, "#{inspect(pattern)}: #{reason}"
      assert reason =~ ~r/\(at character \d+\)$/, reason
    end

    # Every one of them reads under `:pcre`, as in 1.0.2, but the two that are not PCRE.
    for pattern <- ["(?>a)", "a*+", "(?i)a", "\\Qa.b\\E", "\\X", "\\x{41}", "[[:alpha:]]"] do
      assert reads?(pattern, pattern_dialect: :pcre), pattern
    end
  end

  test "ECMA-262's syntax the library has no spelling for is read" do
    assert matches?("^[\\u0000-\\u007F]*$", "plain ascii")
    refute matches?("^[\\u0000-\\u007F]*$", "é")
    assert matches?("^\\u{1F600}$", "😀")
    assert matches?("^\\uD83D\\uDE00$", "😀")
    assert matches?("^[\\uD83D\\uDE00]$", "😀")
    refute matches?("^\\uD83D$", "😀")
    assert matches?("^a[]?b$", "ab")
    refute matches?("[]", "anything")
    assert matches?("^[^]$", "\n")
    assert matches?("^[^]$", "😀")
    assert matches?("^\\cJ$", "\n")
    assert matches?("^\\v$", "\v")
    refute matches?("^\\v$", "\n")
    assert matches?("^(?<año>a)\\k<año>$", "aa")
    assert matches?("^\\p{Lu}\\p{Script=Greek}\\P{L}$", "AΩ1")
    assert matches?("^\\p{Assigned}$", "a")
    refute matches?("^\\p{Assigned}$", "\u{0378}")
    # A back-reference to a group that has not matched matches nothing, as ECMA-262 has it.
    assert matches?("^\\1(a)$", "a")
    assert matches?("^(?:(a)|b)\\1$", "b")

    # Under `:pcre` the first five are refused at startup, as in 1.0.2.
    for pattern <- ["\\u0041", "\\u{1F600}", "\\uD83D\\uDE00", "[]", "[^]"] do
      refute reads?(pattern, pattern_dialect: :pcre), pattern
    end
  end

  # A class holding a property is written as one class of the library's, as a plain class is,
  # not as a group: a repeated group holds memory for each repetition, and 1.0.2 served these
  # at any length the body allows.
  test "a repeated property or class holding one is served at any length, as a plain class is" do
    letters = String.duplicate("a", 200_000)
    marks = String.duplicate("!", 200_000)

    for {pattern, string} <- [
          {"^\\p{L}*$", letters},
          {"^\\P{L}*$", marks},
          {"^[\\p{L}\\d]*$", letters},
          {"^[^\\p{N}]*$", letters},
          {"^[^\\p{L}a-z]+$", marks},
          {"^\\p{Script=Latin}{1,65535}$", String.duplicate("a", 65_535)}
        ] do
      assert matches?(pattern, string), pattern
      assert matches?(pattern, string, pattern_dialect: :pcre), pattern
    end

    refute matches?("^[^\\p{L}a-z]+$", "!a")
    refute matches?("^[\\p{L}\\d]*$", "a!")
  end

  test "the dialect is :ecma or :pcre, and anything else raises" do
    for opts <- [[pattern_dialect: :ecma262], [pattern_dialect: "pcre"], [pattern_dialect: nil]] do
      assert_raise ArgumentError, ~r/pattern_dialect must be :ecma or :pcre/, fn ->
        Schema.validate(%{"s" => "a"}, schema("a"), opts)
      end

      assert_raise ArgumentError, fn -> Schema.check_schema(schema("a"), opts) end
    end

    assert_raise ArgumentError, fn -> Schema.validate(:not_a_map, %{}, pattern_dialect: :x) end
  end

  defmodule PcreCatalog do
    @behaviour BeamMCP.Catalog
    def capabilities do
      %{
        tools: [
          %BeamMCP.ToolSpec{
            name: :lookup,
            command_class: :observe,
            mode: :read_only,
            description: "Looks up.",
            input_schema: %{
              "type" => "object",
              "properties" => %{"id" => %{"type" => "string", "pattern" => "^(?>[a-z]+)\\z"}}
            }
          }
        ],
        resources: [],
        prompts: []
      }
    end
  end

  test "Server.new/1 reads the catalog under its pattern_dialect, and the call under the same" do
    error = assert_raise ArgumentError, fn -> BeamMCP.Server.new(catalog: PcreCatalog) end

    assert error.message =~
             "tool lookup: the schema, property id: pattern is not read as ECMA-262"

    assert error.message =~ "an atomic group"

    assert {:error, _} = BeamMCP.Catalog.validate(PcreCatalog)
    assert :ok = BeamMCP.Catalog.validate(PcreCatalog, pattern_dialect: :pcre)

    state =
      BeamMCP.Server.new(
        catalog: PcreCatalog,
        dispatch: fn _name, args, _opts -> {:ok, args} end,
        pattern_dialect: :pcre
      )

    call = fn id ->
      message = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "lookup",
          "arguments" => %{"id" => id}
        }
      }

      {_state, response} = BeamMCP.Server.handle_message(state, message)
      response
    end

    assert %{"result" => %{"isError" => false}} = call.("abc")
    assert %{"result" => %{"isError" => true}} = call.("abc\n")

    assert_raise ArgumentError, ~r/:pattern_dialect must be :ecma or :pcre/, fn ->
      BeamMCP.Server.new(catalog: PcreCatalog, pattern_dialect: :perl)
    end
  end
end
