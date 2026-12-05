# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# Does the runtime's regular-expression library charge for every construct but the three
# `BeamMCP.Schema` bounds by name? A match the VM is charged too little for does not yield and
# cannot be stopped by counting its work, so the schema checker holds a pattern with `\X`, a
# back-reference or a script run to strings of 16,384 bytes (its moduledoc, "What a check
# costs"). That list is the library's behaviour, read in its source and measured; a new
# release of the runtime could add a fourth. This canary looks for one.
#
# Generated patterns are run against long strings, and the wall time for each reduction the
# process is charged is measured. Ordinary work is tens of nanoseconds a reduction. A run is
# flagged at over 1,000 ns a reduction over at least 5 ms, or when it is still running at 2 s
# and a kill takes over 100 ms to land. A flagged run is measured again, up to three times
# in all, and stays flagged only if every run is: a construct the VM is not charged for goes
# uncharged every time, while a first run's cold start does not recur (a CI runner once put a
# charged pattern at 1,006 ns a reduction over 5 ms; its first run on a workstation took
# five times its later ones, which were charged 95 to 113 ns a reduction).
# Two sets, each with a fixed seed:
#
#   * pcre: patterns written in the library's own syntax, every construct PCRE2 has, as
#     `pattern_dialect: :pcre` admits them. A flagged pattern must hold `\X`, a
#     back-reference (`\1` to `\9`, `\g`, `\k`, `(?P=`) or a script run.
#   * ecma: patterns written in ECMA-262's syntax (the default reading), written out by
#     `BeamMCP.Schema.ECMA` as the checker hands them to the library. A flagged pattern's
#     written-out form must hold a back-reference, the one construct of the three ECMA-262
#     has. (None was flagged when this was written: a back-reference ECMA-262 can write is
#     case-sensitive, and was charged 7 to 109 ns a reduction at 16,000 bytes on OTP 28. The
#     ones the pcre set flags are caseless, `(?i)`, which ECMA-262's pattern cannot ask for.)
#
# A positive control runs first, `\X[0-9]` against a cluster of 8,000 marks: it must be
# flagged, or the measure sees nothing on this machine, and the pcre set must flag at least
# one known construct too. Exits 1 if a flagged pattern holds no known construct, or a
# control fails.
#
#     MIX_ENV=test mix run --no-start tools/uncharged_canary.exs [pcre|ecma|both]
sets =
  case System.argv() do
    [] -> [:pcre, :ecma]
    ["both"] -> [:pcre, :ecma]
    ["pcre"] -> [:pcre]
    ["ecma"] -> [:ecma]
    other -> raise ArgumentError, "expected pcre, ecma or both, got #{inspect(other)}"
  end

n = 16_000
mark = <<0xCC, 0x81>>
dup = fn s -> String.duplicate(s, div(n, byte_size(s))) end

subjects = [
  {"digits", dup.("7") <> "!x"},
  {"a", dup.("a") <> "!x"},
  {"é", dup.("é") <> "!x"},
  {"one cluster of marks", "a" <> dup.(mark) <> "!x"},
  {"CR LF", dup.("\r\n") <> "!x"},
  {"spaces", dup.(" ") <> "!x"},
  {"ab", dup.("ab") <> "!x"},
  {"jamo", dup.("ᄀ") <> "ᅡ!x"},
  {"zwj chain", dup.("👨\u200D") <> "!x"},
  {"flags", dup.("🇦") <> "!x"}
]

pick = fn list -> Enum.at(list, :rand.uniform(length(list)) - 1) end

# The library's own syntax, every construct of PCRE2's.
pcre_piece = fn piece, depth ->
  atoms =
    ~w(a b é 7 [a-z] [^a] [0-9] \\d \\w \\s \\D \\W \\S . \\p{L} \\p{M} \\P{L} \\p{Nd} \\X \\R \\h
       \\v \\N \\b \\B ^ $ \\A \\z \\Z \\G \\1 \\1 [[:alpha:]] [\\p{L}\\d] \\x{301} \\H \\V \\K ! x) ++
      [
        "\\p{Latin}",
        "\\p{sc:Hangul}",
        "\\p{scx:Common}",
        "\\p{Bidi_Class:L}",
        "\\N{U+61}",
        "(?[\\p{L}-[b]])",
        "(?[\\w&\\D])",
        "(?1)",
        "(?R)",
        "(?(1)a|b)",
        "(*COMMIT)",
        "(*PRUNE)",
        "(*SKIP)",
        "(*THEN)",
        "(*ACCEPT)",
        "\\p{Xan}",
        "\\p{Xwd}",
        "\\p{L&}",
        "\\p{Any}"
      ]

  quants = ["", "", "", "*", "+", "?", "{2,}", "*?", "+?", "*+", "++", "{1,300}"]

  case if(depth > 2, do: 1, else: :rand.uniform(14)) do
    k when k <= 5 ->
      pick.(atoms) <> pick.(quants)

    6 ->
      "(" <> piece.(piece, depth + 1) <> piece.(piece, depth + 1) <> ")" <> pick.(quants)

    7 ->
      "(?:" <> piece.(piece, depth + 1) <> "|" <> piece.(piece, depth + 1) <> ")" <> pick.(quants)

    8 ->
      pick.(["(?=", "(?!", "(?>", "(?<=", "(?<!"]) <> piece.(piece, depth + 1) <> ")"

    9 ->
      "(" <> piece.(piece, depth + 1) <> ")\\1" <> pick.(quants)

    10 ->
      pick.(["(?i)", "(?s)", "(?m)", "(?U)", "(?x)", "(?xx)", "(?n)", "(?r)", "(?a)", "(?J)"]) <>
        piece.(piece, depth + 1)

    k when k in [11, 12] ->
      pick.([
        "(*sr:",
        "(*script_run:",
        "(*asr:",
        "(*atomic_script_run:",
        "(*pla:",
        "(*plb:",
        "(*nla:",
        "(*nlb:",
        "(*napla:",
        "(*naplb:",
        "(*atomic:",
        "(*positive_lookahead:",
        "(*non_atomic_positive_lookbehind:",
        "(?|",
        "(?*",
        "(?<*"
      ]) <> piece.(piece, depth + 1) <> ")" <> pick.(["", "", "*", "+", "?"])

    13 ->
      "(" <>
        piece.(piece, depth + 1) <>
        ")" <>
        pick.(["(*scs:(1)", "(*scan_substring:(1)"]) <>
        piece.(piece, depth + 1) <> ")"

    14 ->
      "(?<n>" <>
        piece.(piece, depth + 1) <>
        ")" <>
        pick.([
          "(?&n)",
          "(?P>n)",
          "(?(<n>)a|b)",
          "(?(R)a|b)",
          "(?(DEFINE)(?<d>a))(?&d)",
          "\\g<n>"
        ]) <>
        pick.(quants)
  end
end

# ECMA-262's syntax, every construct it has: classes, the property escapes, `\u`, lookbehind,
# named groups and back-references by number and by name.
ecma_piece = fn piece, depth ->
  atoms =
    ~w(a b é 7 [a-z] [^a] [0-9] \\d \\w \\s \\D \\W \\S . \\p{L} \\p{M} \\P{L} \\p{Nd} \\b \\B ^ $
       [\\p{L}\\d] [^\\s\\p{M}] \\u0301 \\u{1F600} [] [^] \\cJ \\0 ! x) ++
      [
        "\\p{Script=Latin}",
        "\\p{scx=Hang}",
        "\\p{Alphabetic}",
        "\\p{Emoji}",
        "\\p{Any}",
        "\\p{gc=Lu}",
        "\\P{Assigned}"
      ]

  quants = ["", "", "", "*", "+", "?", "{2,}", "*?", "+?", "{1,300}"]

  case if(depth > 2, do: 1, else: :rand.uniform(10)) do
    k when k <= 5 ->
      atom = pick.(atoms)
      if atom in ~w(^ $ \\b \\B), do: atom, else: atom <> pick.(quants)

    6 ->
      "(" <> piece.(piece, depth + 1) <> piece.(piece, depth + 1) <> ")" <> pick.(quants)

    7 ->
      "(?:" <> piece.(piece, depth + 1) <> "|" <> piece.(piece, depth + 1) <> ")" <> pick.(quants)

    8 ->
      pick.(["(?=", "(?!", "(?<=", "(?<!"]) <> piece.(piece, depth + 1) <> ")"

    9 ->
      "(" <> piece.(piece, depth + 1) <> ")\\1"

    10 ->
      "(?<n" <>
        Integer.to_string(depth) <>
        ">" <>
        piece.(piece, depth + 1) <>
        ")\\k<n" <>
        Integer.to_string(depth) <> ">"
  end
end

measure = fn re, subject ->
  parent = self()

  {pid, ref} =
    spawn_monitor(fn ->
      {:reductions, r0} = Process.info(self(), :reductions)
      t0 = System.monotonic_time(:microsecond)

      _ =
        try do
          :re.run(subject, re, [{:capture, :none}, {:match_limit, 50_000}])
        catch
          _, _ -> :raised
        end

      t1 = System.monotonic_time(:microsecond)
      {:reductions, r1} = Process.info(self(), :reductions)
      send(parent, {:took, t1 - t0, r1 - r0})
    end)

  receive do
    {:took, us, reds} ->
      Process.demonitor(ref, [:flush])
      {us, reds, 0}
  after
    2_000 ->
      k = System.monotonic_time(:microsecond)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end

      receive do
        {:took, _, _} -> :ok
      after
        0 -> :ok
      end

      {2_000_000, nil, System.monotonic_time(:microsecond) - k}
  end
end

back_references = [
  "\\1",
  "\\2",
  "\\3",
  "\\4",
  "\\5",
  "\\6",
  "\\7",
  "\\8",
  "\\9",
  "\\g",
  "\\k",
  "(?P="
]

script_runs = ["(*sr:", "(*script_run:", "(*asr:", "(*atomic_script_run:"]

IO.puts(
  "uncharged canary: OTP #{System.otp_release()}, re #{inspect(:re.version())}, " <>
    "subjects of #{n} bytes"
)

# One run's verdict, {us, reds, kill, rate, flagged?}; a flagged run is measured again, and
# the verdict is the first run that is not flagged, or the third that is.
verdict = fn re, subject ->
  Enum.reduce_while(1..3, nil, fn _, _ ->
    {us, reds, kill} = measure.(re, subject)
    rate = if is_integer(reds) and reds > 0, do: us * 1000 / reds, else: 0
    flagged? = (us >= 5_000 and rate > 1_000) or kill > 100_000
    {if(flagged?, do: :cont, else: :halt), {us, reds, kill, rate, flagged?}}
  end)
end

{:ok, control} = :re.compile("\\X[0-9]", [:unicode])

{control_us, control_reds, _control_kill, control_rate, control?} =
  verdict.(control, "a" <> dup.(mark) <> "!x")

IO.puts(
  "positive control, \\X[0-9] against a cluster of marks: " <>
    if(control?,
      do: "flagged, #{round(control_rate)} ns a reduction over #{div(control_us, 1000)} ms",
      else: "FAILED, not flagged (#{control_us} us, #{inspect(control_reds)} reductions)"
    )
)

failed =
  for set <- sets do
    {seed, count, piece, known, label} =
      case set do
        :pcre ->
          {41, 400, pcre_piece, ["\\X" | back_references] ++ script_runs,
           "\\X, a back-reference or a script run"}

        :ecma ->
          {75, 400, ecma_piece, back_references, "a back-reference"}
      end

    :rand.seed(:exsss, {11, 22, seed})
    patterns = for _ <- 1..count, do: piece.(piece, 0) <> piece.(piece, 0)

    # What the library is handed: the pattern itself under pcre, the written-out form under
    # ecma (a pattern the reader refuses is never handed to it).
    sources =
      case set do
        :pcre ->
          Enum.uniq(patterns)

        :ecma ->
          for p <- Enum.uniq(patterns), {:ok, s} <- [BeamMCP.Schema.ECMA.translate(p)], do: s
      end

    compiled =
      for s <- sources, {:ok, re} <- [:re.compile(s, [:unicode, :dollar_endonly])], do: {s, re}

    rows =
      for {s, re} <- compiled, {name, subject} <- subjects do
        {us, reds, kill, rate, flagged?} = verdict.(re, subject)
        {s, name, us, reds, kill, rate, flagged?}
      end

    flagged = Enum.filter(rows, &elem(&1, 6))
    {known_ones, unknown} = Enum.split_with(flagged, &String.contains?(elem(&1, 0), known))

    IO.puts(
      "#{set} (seed #{seed}): #{count} generated, #{length(compiled)} handed to the library, " <>
        "#{length(rows)} runs; flagged #{length(flagged)}: #{length(known_ones)} hold #{label}, " <>
        "#{length(unknown)} do not"
    )

    # The pcre set's patterns hold the three constructs often enough that a set that flags
    # none of them has measured nothing; the ecma set's need not flag any.
    known? = set == :ecma or known_ones != []

    if known_ones != [] do
      worst = known_ones |> Enum.map(&elem(&1, 5)) |> Enum.max() |> round()
      IO.puts("  the known constructs flagged, worst #{worst} ns a reduction")
    end

    if not known?, do: IO.puts("  FAILED: no known construct was flagged")

    for {s, name, us, reds, kill, rate, _} <-
          Enum.take(Enum.sort_by(unknown, &(-elem(&1, 5))), 25) do
      IO.puts(
        "  NOT KNOWN: #{inspect(s)} on #{name}: #{div(us, 1000)} ms, #{inspect(reds)} reductions, " <>
          "#{round(rate)} ns a reduction, kill #{div(kill, 1000)} ms"
      )
    end

    if unknown != [] or not known?, do: set
  end
  |> Enum.reject(&is_nil/1)
  |> then(&if(control?, do: &1, else: [:control | &1]))

if failed != [] do
  IO.puts("uncharged canary: FAILED for #{Enum.join(failed, " and ")}")
  System.halt(1)
end

IO.puts("uncharged canary: every flagged run holds a construct the checker bounds")
