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
    not control?(uri) and assign?(tokens(template), uri, uri, 0)
  end

  defp tokens(template) do
    ~r/\{[^}]*\}/
    |> Regex.split(template, include_captures: true)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn
      "{+" <> _ -> :reserved
      "{" <> _ -> :segment
      literal -> {:literal, literal}
    end)
  end

  # `uri` is the whole uri and `at` the offset reached, so a rule may look past a value's end.
  defp assign?([], rest, _uri, _at), do: rest == ""

  defp assign?([{:literal, literal} | more], rest, uri, at) do
    case rest do
      <<^literal::binary-size(byte_size(literal)), after_it::binary>> ->
        assign?(more, after_it, uri, at + byte_size(literal))

      _ ->
        false
    end
  end

  defp assign?([kind | more], rest, uri, at) do
    Enum.any?(1..byte_size(rest)//1, fn length ->
      <<_value::binary-size(length), after_it::binary>> = rest

      (kind == :reserved or segment?(uri, at, length)) and
        assign?(more, after_it, uri, at + length)
    end)
  end

  # One segment: no separator, raw or percent-encoded, begins inside the value; and the
  # value, read to the end of a `%2E` it stops inside, is not one or two dots.
  defp segment?(uri, at, length) do
    no_separator? =
      Enum.all?(at..(at + length - 1)//1, fn i ->
        not separator_at?(binary_part(uri, i, byte_size(uri) - i))
      end)

    no_separator? and not dots?(binary_part(uri, at, byte_size(uri) - at), length, 0)
  end

  defp separator_at?(<<c, _::binary>>) when c in [?/, ?\\], do: true
  defp separator_at?(<<?%, ?2, f, _::binary>>) when f in [?F, ?f], do: true
  defp separator_at?(<<?%, ?5, c, _::binary>>) when c in [?C, ?c], do: true
  defp separator_at?(_other), do: false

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
    "%2E",
    "%2F",
    "%5c",
    ".."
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

  test "the generated pairs meet both answers and every rule" do
    pairs = Enum.take(template_and_uri(), 20_000)
    answers = Enum.frequencies_by(pairs, fn {t, u} -> slow_match?(t, u) end)

    assert answers[true] > 2_000, inspect(answers)
    assert answers[false] > 2_000, inspect(answers)
    assert Enum.any?(pairs, fn {t, u} -> slow_match?(t, u) and t =~ "{v}" and u =~ "%2E" end)
    assert Enum.any?(pairs, fn {t, u} -> slow_match?(t, u) and t =~ "{+v}" and u =~ "%2F" end)
  end

  # ---- what an answer costs ---------------------------------------------------------------

  # Each of these cost seconds on 1.0.1 at these sizes (37 s for the first at 600 KB; the
  # second and third reached the regex library's step limit at 4.4 s from 8 KB up). The bound
  # is two seconds on a loaded machine; a walk of the uri is tens of milliseconds.
  test "a uri is walked once: variables that share a segment do not cost its square" do
    for {template, unit, lead} <- [
          {"x://{a}-{b}/end", "a-", ""},
          {"x://{a}-{b}-{c}/end", "a-", ""},
          {"x://v{a}.{b}.{c}/end", "1.", "v"},
          {"r://{+owner}/blob/{+path}/raw/{+rest}", "x/blob/x/raw/", ""},
          {"x://{a}{b}{c}{d}/end", "ab", ""}
        ] do
      [scheme, _] = String.split(template, "://", parts: 2)
      uri = scheme <> "://" <> lead <> String.duplicate(unit, 300_000) <> "/nope"

      {micros, answer} = :timer.tc(fn -> Catalog.template_matches?(template, uri) end)

      assert micros < 2_000_000,
             "#{template}: #{div(micros, 1000)} ms for a #{byte_size(uri)}-byte uri"

      assert is_boolean(answer)
    end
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

  test "a value may not stop inside the %2E that would make it a dot segment" do
    refute Catalog.template_matches?("x://d/{a}2E", "x://d/%2E")
    refute Catalog.template_matches?("x://d/{a}E", "x://d/.%2E")
    assert Catalog.template_matches?("x://d/{a}2E", "x://d/a%2E")
  end
end
