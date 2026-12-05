# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.CatalogTemplateTest do
  @moduledoc """
  The matcher behind `BeamMCP.Catalog.readable?/2`: what it answers, and what an answer costs.

  Until 1.0.2 a template was turned into one regular expression, and the library that ran it
  backtracks. A template with two variables in one segment cost the square of the uri: 37
  seconds for one 600 KB `resources/read`, measured on 1.0.1. The matcher now walks the uri
  once and keeps the set of places in the template it may be at.

  Its answers are held here to a second matcher written the slow way, straight from the rule:
  there is some way to give every variable a value. That one tries every way.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias BeamMCP.Catalog

  # ---- the rule, written the slow way ---------------------------------------------------

  defp slow_match?(template, uri) do
    not control?(uri) and String.valid?(unescaped(uri)) and
      assign?(tokens(template), uri, uri, 0)
  end

  # A `{var}` is `:host` when what the template spells before it is a scheme, `//`, and
  # nothing that ends an authority: it stands in the host, the port or the userinfo.
  defp tokens(template) do
    pieces =
      ~r/\{[^}]*\}/
      |> Regex.split(template, include_captures: true)
      |> Enum.reject(&(&1 == ""))

    {tokens, _before} =
      Enum.map_reduce(pieces, "", fn
        "{+" <> _, before -> {:reserved, before <> "v"}
        "{" <> _, before -> {if(authority?(before), do: :host, else: :segment), before <> "v"}
        literal, before -> {{:literal, literal}, before <> literal}
      end)

    tokens
  end

  defp authority?(before),
    do: Regex.match?(~r/\A(?:[A-Za-z][A-Za-z0-9+.\-]*:)?\/\/[^\/?#\\]*\z/, before)

  # Percent-decoded once; a `%` that begins no escape is itself.
  defp unescaped(<<?%, a, b, rest::binary>>)
       when (a in ?0..?9 or a in ?A..?F or a in ?a..?f) and
              (b in ?0..?9 or b in ?A..?F or b in ?a..?f),
       do: <<String.to_integer(<<a, b>>, 16)>> <> unescaped(rest)

  defp unescaped(<<byte, rest::binary>>), do: <<byte>> <> unescaped(rest)
  defp unescaped(<<>>), do: <<>>

  # `uri` is the whole uri and `at` the offset reached, so a rule may look past a value's end.
  defp assign?([], rest, _uri, _at), do: rest == ""

  defp assign?([{:literal, literal} | more], rest, uri, at) do
    size = byte_size(literal)

    String.starts_with?(rest, literal) and
      assign?(more, binary_part(rest, size, byte_size(rest) - size), uri, at + size)
  end

  defp assign?([kind | more], rest, uri, at) do
    Enum.any?(1..byte_size(rest)//1, fn length ->
      after_it = binary_part(rest, length, byte_size(rest) - length)

      (kind == :reserved or segment?(kind, uri, at, length)) and
        assign?(more, after_it, uri, at + length)
    end)
  end

  # One segment: no separator, raw or percent-encoded, begins inside the value; and the
  # value, read to the end of a `%2E` it stops inside, is not one or two dots.
  defp segment?(kind, uri, at, length) do
    no_separator? =
      Enum.all?(at..(at + length - 1)//1, fn i ->
        here = binary_part(uri, i, byte_size(uri) - i)
        not separator_at?(here) and not (kind == :host and authority_mark_at?(here))
      end)

    no_separator? and not dots?(binary_part(uri, at, byte_size(uri) - at), length, 0)
  end

  defp separator_at?(<<c, _::binary>>) when c in [?/, ?\\, ??, ?#], do: true
  defp separator_at?(<<?%, ?2, f, _::binary>>) when f in [?F, ?f], do: true
  defp separator_at?(<<?%, ?5, c, _::binary>>) when c in [?C, ?c], do: true
  defp separator_at?(<<?%, ?2, ?3, _::binary>>), do: true
  defp separator_at?(<<?%, ?3, f, _::binary>>) when f in [?F, ?f], do: true
  defp separator_at?(_other), do: false

  # What divides an authority: `:`, `@`, `[`, `]`, raw or percent-encoded.
  defp authority_mark_at?(<<c, _::binary>>) when c in [?:, ?@, ?[, ?]], do: true
  defp authority_mark_at?(<<?%, ?3, a, _::binary>>) when a in [?A, ?a], do: true
  defp authority_mark_at?(<<?%, ?4, ?0, _::binary>>), do: true
  defp authority_mark_at?(<<?%, ?5, b, _::binary>>) when b in [?B, ?b, ?D, ?d], do: true
  defp authority_mark_at?(_other), do: false

  # Whether the first `left` bytes are dot units and nothing else, one or two of them. A unit
  # is `.` or `%2E`; a `%2E` the value ends inside still counts whole.
  defp dots?(_rest, left, units) when left <= 0, do: units in [1, 2]
  defp dots?(<<?., rest::binary>>, left, units), do: dots?(rest, left - 1, units + 1)

  defp dots?(<<?%, ?2, e, rest::binary>>, left, units) when e in [?E, ?e],
    do: dots?(rest, left - 3, units + 1)

  defp dots?(_other, _left, _units), do: false

  defp control?(<<c, _::binary>>) when c < 0x20 or c == 0x7F, do: true

  defp control?(<<?%, a, b, _::binary>>)
       when (a in [?0, ?1] and (b in ?0..?9 or b in ?A..?F or b in ?a..?f)) or
              (a == ?7 and b in [?F, ?f]),
       do: true

  defp control?(<<0xC2, c, _::binary>>) when c in 0x80..0x9F, do: true
  defp control?(<<0xE2, 0x80, c, _::binary>>) when c in [0xA8, 0xA9], do: true

  defp control?(<<?%, c, ?2, ?%, a, b, _::binary>>)
       when c in [?C, ?c] and a in [?8, ?9] and (b in ?0..?9 or b in ?A..?F or b in ?a..?f),
       do: true

  defp control?(<<?%, e, ?2, ?%, ?8, ?0, ?%, a, b, _::binary>>)
       when e in [?E, ?e] and a in [?A, ?a] and b in [?8, ?9],
       do: true

  defp control?(<<_c, rest::binary>>), do: control?(rest)
  defp control?(<<>>), do: false

  # ---- generators: a small alphabet, so every rule is met often --------------------------

  @alphabet [
    "a",
    "b",
    "-",
    ".",
    "/",
    "\\",
    "%",
    "2",
    "5",
    "E",
    "e",
    "F",
    "C",
    "0",
    "1",
    "7",
    "\n",
    "?",
    "#",
    "\u0085",
    "%C2%85",
    "%2E",
    "%2F",
    "%5c",
    "..",
    ":",
    "@",
    "[",
    "//",
    "x://",
    "3",
    "A",
    "%3A",
    "%40",
    "%5D",
    "%23",
    "%3f",
    "%C0%AF",
    "%FF",
    <<0xFF>>
  ]

  defp text(max), do: StreamData.map(list_of(member_of(@alphabet), max_length: max), &Enum.join/1)

  defp piece do
    frequency([
      {3, map(text(3), &{:literal, &1})},
      {2, constant({:variable, "{v}"})},
      {2, constant({:variable, "{+v}"})}
    ])
  end

  defp template_and_uri do
    gen all(
          pieces <- list_of(piece(), max_length: 6),
          values <- list_of(text(4), length: length(pieces)),
          noise <- text(3),
          how <- member_of([:expanded, :expanded, :with_tail, :with_head, :noise])
        ) do
      template = Enum.map_join(pieces, fn {_kind, text} -> text end)

      expanded =
        pieces
        |> Enum.zip(values)
        |> Enum.map_join(fn
          {{:literal, literal}, _value} -> literal
          {{:variable, _}, value} -> value
        end)

      uri =
        case how do
          :expanded -> expanded
          :with_tail -> expanded <> noise
          :with_head -> noise <> expanded
          :noise -> noise
        end

      {template, uri}
    end
  end

  property "the matcher answers as the rule written the slow way does" do
    check all({template, uri} <- template_and_uri(), max_runs: 20_000) do
      assert Catalog.template_matches?(template, uri) == slow_match?(template, uri),
             "template #{inspect(template)}, uri #{inspect(uri)}: the rule says " <>
               "#{slow_match?(template, uri)}"
    end
  end

  # 20,000 pairs from a fixed seed, so the test below says the same thing every run. It is
  # about what the generator can reach, not about the matcher, and a sample drawn afresh
  # each run failed once in the gate: no pair of that 20,000 met the rarest rule (it is met
  # by 2 to 7 pairs of 20,000, measured over twelve seeds).
  defp sample(seed \\ 1) do
    {:ok, _} =
      StreamData.check_all(
        template_and_uri(),
        [initial_seed: {seed, seed, seed}, max_runs: 20_000],
        fn pair ->
          Process.put(:sample, [pair | Process.get(:sample, [])])
          {:ok, nil}
        end
      )

    Process.delete(:sample)
  end

  test "the generated pairs meet both answers and every rule" do
    pairs = sample()
    assert length(pairs) == 20_000
    answers = Enum.frequencies_by(pairs, fn {t, u} -> slow_match?(t, u) end)

    assert answers[true] > 2_000, inspect(answers)
    assert answers[false] > 2_000, inspect(answers)
    assert Enum.any?(pairs, fn {t, u} -> slow_match?(t, u) and t =~ "{v}" and u =~ "%2E" end)
    assert Enum.any?(pairs, fn {t, u} -> slow_match?(t, u) and t =~ "{+v}" and u =~ "%2F" end)
    assert Enum.any?(pairs, fn {t, u} -> slow_match?(t, u) and :host in tokens(t) end)

    assert Enum.any?(pairs, fn {t, u} ->
             :host in tokens(t) and not slow_match?(t, u) and
               slow_match?(String.replace(t, "//", "/."), String.replace(u, "//", "/."))
           end)

    assert Enum.any?(pairs, fn {_t, u} -> not String.valid?(unescaped(u)) end)
  end

  # ---- what an answer costs ---------------------------------------------------------------

  # Each of these cost seconds on 1.0.1 at these sizes (37 s for the first at 600 KB; the
  # second and third reached the regex library's step limit at 4.4 s from 8 KB up). The cost
  # is counted in reductions, the scheduler's own measure of work, which does not depend on the
  # machine: a two-second wall-clock bound here failed twice on hosted runners (2,005 and
  # 2,030 ms) for a walk that takes 324 ms on a workstation. Measured on OTP 28.5.0.9: every
  # template's reductions double when the uri doubles, at 1 to 65 a byte, and are the same
  # count on a quiet machine and on one core shared with three busy loops. A walk that costs the
  # square of the uri would cost four times as much at twice the size. Nothing here is timed:
  # the waits are long enough that only a hang ends them.
  @tag timeout: 600_000
  test "a uri is walked once: variables that share a segment do not cost its square" do
    for {template, unit, lead} <- [
          {"x://{a}-{b}/end", "a-", ""},
          {"x://{a}-{b}-{c}/end", "a-", ""},
          {"x://v{a}.{b}.{c}/end", "1.", "v"},
          {"r://{+owner}/blob/{+path}/raw/{+rest}", "x/blob/x/raw/", ""},
          {"x://{a}{b}{c}{d}/end", "ab", ""}
        ] do
      [scheme, _] = String.split(template, "://", parts: 2)
      uri = fn copies -> scheme <> "://" <> lead <> String.duplicate(unit, copies) <> "/nope" end

      {small, answer} = walk(template, uri.(75_000))
      {large, ^answer} = walk(template, uri.(150_000))
      bytes = byte_size(uri.(150_000))

      assert is_boolean(answer)

      assert large < 2.5 * small,
             "#{template}: #{small} reductions at 75,000 copies, #{large} at 150,000"

      assert large < 100 * bytes,
             "#{template}: #{large} reductions for a #{bytes}-byte uri, #{div(large, bytes)} a byte"
    end
  end

  # The reductions one call to the walk costs, counted in a process of its own.
  defp walk(template, uri) do
    parent = self()

    spawn_link(fn ->
      {:reductions, before} = Process.info(self(), :reductions)
      answer = Catalog.template_matches?(template, uri)
      {:reductions, later} = Process.info(self(), :reductions)
      send(parent, {:walked, later - before, answer})
    end)

    assert_receive {:walked, spent, answer}, 300_000
    {spent, answer}
  end

  test "twice the uri costs about twice, not four times" do
    template = "x://{a}-{b}/end"

    reductions = fn copies ->
      uri = "x://" <> String.duplicate("a-", copies) <> "/nope"
      parent = self()

      spawn_link(fn ->
        {:reductions, before} = Process.info(self(), :reductions)
        false = Catalog.template_matches?(template, uri)
        {:reductions, later} = Process.info(self(), :reductions)
        send(parent, {:spent, later - before})
      end)

      assert_receive {:spent, spent}, 30_000
      spent
    end

    small = reductions.(50_000)
    large = reductions.(100_000)
    assert large < 3 * small, "#{small} reductions for 100 KB and #{large} for 200 KB"
  end

  # The whole uri is decoded once before any template is tried, to ask whether it is UTF-8.
  # A `%` that begins no escape is itself; the first cut rebuilt the rest of the uri for
  # each one, and a uri of them cost the square of its length (1 MiB: 6.5 s, measured).
  test "a uri of % bytes that begin no escape is read once" do
    reductions = fn n ->
      uri = "x://d/" <> String.duplicate("%", n)
      parent = self()

      spawn_link(fn ->
        {:reductions, before} = Process.info(self(), :reductions)
        true = Catalog.template_matches?("x://d/{id}", uri)
        {:reductions, later} = Process.info(self(), :reductions)
        send(parent, {:spent, later - before})
      end)

      assert_receive {:spent, spent}, 30_000
      spent
    end

    small = reductions.(100_000)
    large = reductions.(200_000)
    assert large < 3 * small, "#{small} reductions for 100 KB and #{large} for 200 KB"

    uri = "x://d/" <> String.duplicate("%", 1_000_000)
    {micros, true} = :timer.tc(fn -> Catalog.template_matches?("x://d/{id}", uri) end)
    assert micros < 2_000_000, "#{div(micros, 1000)} ms"
  end

  test "a long quiet stretch is skipped, not walked: a 1 MB id costs little" do
    uri = "file:///docs/" <> String.duplicate("a", 1_000_000)
    {micros, true} = :timer.tc(fn -> Catalog.template_matches?("file:///docs/{name}", uri) end)
    assert micros < 500_000, "#{div(micros, 1000)} ms"
  end

  # ---- answers worth reading on their own ---------------------------------------------------

  test "some way to give every variable a value is enough, wherever its literal repeats" do
    assert Catalog.template_matches?("r://{+path}/raw/{name}", "r://a/raw/b/raw/c")
    assert Catalog.template_matches?("x://{+a}x{b}/y", "x://1x/x2/y")
    assert Catalog.template_matches?("x://d/{name}.json", "x://d/a.json.json")
    assert Catalog.template_matches?("x://{a}{b}", "x://ab")
    refute Catalog.template_matches?("x://{a}{b}", "x://a")
    assert Catalog.template_matches?("{+all}", "anything/at/all")
    refute Catalog.template_matches?("{+all}", "")
    assert Catalog.template_matches?("", "")
    refute Catalog.template_matches?("", "a")
    assert Catalog.template_matches?("x://aab/{v}", "x://aab/1")
    assert Catalog.template_matches?("{+p}aab", "aaaab")
  end

  # A `{var}` is one segment of a path, or one label of a host, and `?` and `#` end both: a
  # reader that parses the uri reads what follows them as a query or a fragment. Until 1.0.2
  # they were plain bytes, so a client moved the literal after a variable out of the path,
  # or out of the host, and the template still matched. Found by the review of the 1.0.2
  # candidate.
  test "{var} does not take a raw ? or #, which would end the path or the host it stands in" do
    for {template, uri, field, read_as} <- [
          {"file:///docs/{name}.txt", "file:///docs/secret.key#.txt", :path, "/docs/secret.key"},
          {"file:///docs/{name}.txt", "file:///docs/secret.key?.txt", :path, "/docs/secret.key"},
          {"x://docs/{id}/meta", "x://docs/secret?/meta", :path, "/secret"},
          {"https://{tenant}.example.com/x", "https://evil.test#.example.com/x", :host,
           "evil.test"},
          {"https://{tenant}.example.com/x", "https://evil.test?.example.com/x", :host,
           "evil.test"}
        ] do
      # What a reader that parses the uri would have been handed.
      assert Map.fetch!(URI.parse(uri), field) == read_as
      refute Catalog.template_matches?(template, uri), uri
    end

    # A query the template itself spells is literal text and still matches.
    assert Catalog.template_matches?("x://search?q={q}", "x://search?q=beam")
    refute Catalog.template_matches?("x://search?q={q}", "x://search?q=beam#frag")

    # The encoding of either is not taken, as `%2F` is not: a reader that decodes the uri
    # and then parses it reads a query or a fragment there. The candidate for 1.0.2 took
    # them and said a reader parses first.
    for uri <- ["x://d/what%3F", "x://d/what%3f", "x://d/c%23", "x://d/a%23b"] do
      refute Catalog.template_matches?("x://d/{id}", uri), uri
    end

    once = URI.decode("file:///docs/secret.key%23.txt")
    assert URI.parse(once).path == "/docs/secret.key"
    refute Catalog.template_matches?("file:///docs/{name}.txt", "file:///docs/secret.key%23.txt")
    # Reserved expansion carries them, as it carries a separator.
    assert Catalog.template_matches?("x://d/{+rest}", "x://d/a?b#c")
  end

  # A `{var}` in the authority of a template was held to a path segment's rule, and a path
  # segment may hold a colon. In an authority `:` begins the port, `@` ends the userinfo and
  # `[` `]` hold an address: each moved the host a parser reads off the template's literal.
  test "{var} in an authority does not take what divides an authority" do
    template = "https://{tenant}.example.com/x"

    for uri <- [
          "https://evil.test:443.example.com/x",
          "https://evil.test:.example.com/x",
          "https://[evil.test].example.com/x"
        ] do
      assert URI.parse(uri).host == "evil.test"
      refute Catalog.template_matches?(template, uri), uri
    end

    for uri <- [
          "https://user@evil.example.com/x",
          "https://a%3A80.example.com/x",
          "https://a%40b.example.com/x",
          "https://%5Bv%5D.example.com/x"
        ] do
      refute Catalog.template_matches?(template, uri), uri
    end

    assert Catalog.template_matches?(template, "https://acme.example.com/x")
    assert Catalog.template_matches?(template, "https://a-b.c.example.com/x")
    refute Catalog.template_matches?("x://{host}:{port}/", "x://a:b:c/")
    assert Catalog.template_matches?("x://{host}:{port}/", "x://a:80/")
    refute Catalog.template_matches?("//{host}/x", "//a@b/x")

    # Past the authority a colon is a path's own character, as it was.
    assert Catalog.template_matches?("x://d/{id}", "x://d/a:b@c")
    assert Catalog.template_matches?("urn:x:{a}//{b}", "urn:x:a//b:c")
    assert Catalog.template_matches?("doc:{id}", "doc:a:b")
  end

  # `%C0%AF` is not the encoding of any character: it is the two-byte form of `/` that
  # UTF-8 forbids, and a reader that decodes leniently reads the slash. No rule for a value
  # sees a separator there, so the question is asked of the whole uri.
  test "a uri whose escapes do not decode to UTF-8 matches no template" do
    for uri <- [
          "x://d/a%C0%AFb",
          "x://d/%C0%AE%C0%AE",
          "x://d/a%C0%8Ab",
          "x://d/a%FFb",
          "x://d/a%ED%A0%80b",
          "x://d/a" <> <<0xFF>> <> "b"
        ] do
      refute Catalog.template_matches?("x://d/{id}", uri), uri
      refute Catalog.template_matches?("x://d/{+rest}", uri), uri
    end

    # A character spelt half raw and half escaped: the uri is not UTF-8 as it stands, and
    # a reader that decodes once reads NEL or a line separator. (No JSON string is such a
    # uri; a host calling `readable?/2` with bytes of its own may hold one.)
    for uri <- [
          "x://d/a" <> <<0xC2>> <> "%85b",
          "x://d/a%C2" <> <<0x85>> <> "b",
          "x://d/a" <> <<0xE2, 0x80>> <> "%A8b",
          "x://d/a" <> <<0xE2>> <> "%80%A8b",
          "x://d/a%E2" <> <<0x80, 0xA8>> <> "b",
          "x://d/a%E2%80" <> <<0xA9>> <> "b"
        ] do
      refute Catalog.template_matches?("x://d/{id}", uri), inspect(uri)
      refute Catalog.template_matches?("x://d/{+rest}", uri), inspect(uri)
    end

    # Escapes that are UTF-8, and a `%` that begins no escape, are what they were.
    for uri <- ["x://d/caf%C3%A9", "x://d/%E6%97%A5", "x://d/100%", "x://d/a%2", "x://d/a%zz"] do
      assert Catalog.template_matches?("x://d/{id}", uri), uri
    end
  end

  test "no variable takes a line break of any kind: C1 controls, U+2028, U+2029, raw or encoded" do
    for bad <- ["\u0085", "\u0080", "\u009F", "\u2028", "\u2029"] do
      encoded = for <<byte <- bad>>, into: "", do: "%" <> Base.encode16(<<byte>>)

      for value <- [bad, encoded, String.downcase(encoded)],
          template <- ["x://d/{v}", "x://d/{+v}"] do
        refute Catalog.template_matches?(template, "x://d/a" <> value <> "b"),
               "#{template} matched #{inspect(value)}"
      end
    end

    # The characters beside them are not line breaks and still match.
    for fine <- ["\u00A0", "\u00E9", "\u2027", "\u202A", "%C2%A0", "%E2%80%A7"] do
      assert Catalog.template_matches?("x://d/{v}", "x://d/a" <> fine <> "b"), inspect(fine)
    end
  end

  test "a value may not stop inside the %2E that would make it a dot segment" do
    refute Catalog.template_matches?("x://d/{a}2E", "x://d/%2E")
    refute Catalog.template_matches?("x://d/{a}E", "x://d/.%2E")
    assert Catalog.template_matches?("x://d/{a}2E", "x://d/a%2E")
  end
end
