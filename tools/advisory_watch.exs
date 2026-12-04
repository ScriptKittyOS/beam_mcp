# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The advisories the dependency audit cannot see yet.
#
#     elixir tools/advisory_watch.exs              read mix.lock, the registry, each source
#                                                  repository and GitHub's advisory database;
#                                                  print one line per finding
#     elixir tools/advisory_watch.exs --self-test  the readers against fixed cases, offline
#
# WHY. `mix hex.audit` (tools/audit.sh) reads OSV, and OSV imports a package repository's
# GitHub advisory some time after the repository publishes it. On 2026-11-29 Bandit's
# GHSA-j9wq-h5xx-5qx5 (published by its repository 2026-11-16, `<= 1.14.1`, fixed 1.15.0) was
# a 404 from api.osv.dev and from GitHub's global advisory database, and an OSV query for
# bandit 1.14.1 listed nothing: the audit would have passed a lock on a version it covers. So
# this reads the source of the advisory itself: for every hex package in the lock, every GitHub
# repository its registry entry links to, and each repository's published security advisories
# from GitHub's API, and it holds the locked version to each advisory's vulnerable range.
#
# AND THE GLOBAL DATABASE, BESIDE THE REPOSITORIES, NOT IN THEIR PLACE. A review (2026-12-01)
# found what the repository read cannot see: an advisory filed in a repository other than the
# package's own. So each package is also asked of GitHub's global advisory database by name and
# version (`ecosystem=erlang`, `affects=<package>@<version>`). It cannot replace the repository
# read: on 2026-12-02 the global database held 7 advisories for bandit, the newest published
# 2026-05-19, and Bandit's repository published 28, the newest 2026-11-16.
#
# WHAT IS NOT MATCHED IS NOT CLEAN. An advisory in a package's repository names what it covers
# by ecosystem and package name, typed by its author. An entry for a package of another
# registry (npm, pip, ...) is not about this one. An entry for another hex package (one the
# registry has had since before the advisory was published) is set aside, not dropped: when
# its range covers the locked version, or cannot be read, it is printed on a "set aside:" line
# for a person to read, and does not change the exit. Anyone could have registered that name
# before the advisory, and only a person can tell a sibling package's entry from a spelling of
# this one; until 1.1.0 such an entry was dropped without a line. Any other entry (the
# ecosystem "other", none at all, a name spelled another way) may be: its range is held to the
# locked version as if it named this package. A name is compared without its case and without
# its separators, since an author types a module's name for a package's (`ThousandIsland` for
# `thousand_island`). An advisory with no entry at all, or one the global database says
# affects this version and this reader cannot find the range for, or an answer in a shape
# this reader does not know, is NOT MEASURED. Until 1.0.2 all of these were passed over as
# clean.
#
# Every string from an API is printed quoted, with each character outside printable ASCII as
# an escape: an advisory's summary is text a stranger wrote, and this prints into a CI log.
#
# It is the audit's second half, not a replacement: the audit sees advisories filed in OSV
# that a repository never published (the EEF CNA's, for one), and this sees the repository's
# before OSV does. Each finding says whether OSV knows its GHSA yet.
#
# Exit codes, as tools/audit.sh's:
#     0  measured, clean: every locked hex package read, no advisory covers its version
#     1  measured, not clean: one "advised:" line per finding
# A "set aside:" line (above) changes none of these.
#     2  NOT MEASURED: a fetch failed, or a range could not be read; the reason is printed
# A package whose registry entry names no GitHub repository is listed as "unwatched" and does
# not change the exit: it is a hole in this instrument's reach, said, not a failure of the
# lock (the global database is still asked about it). Needs Erlang/OTP 27 or later (`:json`) and network access; no Mix project, no deps.

defmodule AdvisoryWatch do
  @ua ~c"beam_mcp-advisory-watch (+https://github.com/ScriptKittyOS/beam_mcp)"

  # The names in advisories that one run asks the registry about. Each is a request, an
  # advisory's author types as many entries as they like, and a run that asked about every
  # one could be held for half a minute a name (a last pass). A run of this repository's
  # lock asks about a handful.
  @registry_questions 64

  # ---- the range reader --------------------------------------------------------------------

  # GitHub writes a vulnerable range in the ecosystem's own words: ">= 0.3.7, <= 1.14.1",
  # "< 1.14.0", ">= 0.6.0 and < 1.13.0", "<=1.12.4", or a bare version for one release. Each
  # clause becomes an Elixir requirement clause. Anything else is unreadable, and unreadable
  # is NOT MEASURED.
  #
  # A VERSION WITH FEWER THAN THREE NUMBERS is padded with zeros where that is exact and
  # nowhere else. "< 1.14" and ">= 1.14" mean "< 1.14.0" and ">= 1.14.0" whatever the author
  # had in mind. "<= 1.14", "> 1.14" and a bare "1.14" do not: they may mean every 1.14.x,
  # and padded they covered 1.14.0 alone, so 1.14.1 read as clean (a review of the 1.0.2
  # candidate). Those are unreadable.
  #
  # A RANGE IS ONE INTERVAL OR ONE VERSION. Every clause is joined with "and", which is what
  # a comma means in ">= 0.3.7, <= 1.14.1". An author also types a comma for "or": a list of
  # releases ("1.3.0, 1.3.1"), or two ranges ("< 1.2.0, >= 1.3.0, < 1.3.2"). Joined with
  # "and" those parse, into a requirement no version satisfies, and the advisory read as
  # clean (a review of the 1.0.2 candidate; until then they were not looked for). So a range
  # is read only as one version, or as at most one lower and one upper bound with something
  # between them. A version whose pre-release part begins as a version does ("1.0.0-1.4.0",
  # "1.0.0-1.4.x", "1.0.0-v1.4.0", "1-2") is a hyphen range in another registry's words, and
  # is unreadable too.
  def requirement(range) when is_binary(range) do
    # Every clause between separators is read, the empty ones too: a first cut dropped
    # them, so `1.0.0,` and `, 1.0.0` (a list cut short, or "and up" typed with a comma)
    # read as 1.0.0 alone. An empty clause is no clause `clause/1` reads.
    clauses = range |> String.split([",", " and "]) |> Enum.map(&String.trim/1)

    with {:ok, parts} <- clauses |> Enum.map(&clause/1) |> collect(),
         true <- one_interval?(parts),
         joined = Enum.map_join(parts, " and ", fn {op, v} -> "#{op} #{v}" end),
         {:ok, req} <- Version.parse_requirement(joined) do
      {:ok, req}
    else
      _ -> {:error, {:unreadable_range, range}}
    end
  end

  # A HYPHEN WITH NO OPERATOR BEFORE THE VERSION is unreadable. "1.0.0-latest" is "1.0.0 and
  # everything after it" as some authors type it, and it parses as one pre-release version
  # (a cut read it so, and a locked 1.2.0 read clean); "1.0.0-rc.1" may be one pre-release
  # or the start of the same thing. Behind an operator ("= 1.0.0-rc.1", "< 1.0.0-rc.2") a
  # version with a hyphen is a version, and is read.
  defp clause(text) do
    case Regex.run(~r/^(>=|<=|>|<|==|=)?\s*v?([0-9][0-9A-Za-z.\-+]*)$/, text) do
      [_, "", v] -> if String.contains?(v, "-"), do: :error, else: bound("", v)
      [_, op, v] -> bound(op, v)
      _ -> :error
    end
  end

  defp bound(op, v), do: with({:ok, v} <- pad(v, op(op)), do: {:ok, {op(op), v}})

  defp one_interval?([{"==", _version}]), do: true

  defp one_interval?(parts) do
    lowers = for {op, v} <- parts, op in [">", ">="], do: {op, Version.parse!(v)}
    uppers = for {op, v} <- parts, op in ["<", "<="], do: {op, Version.parse!(v)}

    case {lowers, uppers} do
      _ when length(lowers) + length(uppers) != length(parts) -> false
      {[_], []} -> true
      {[], [_]} -> true
      {[{low_op, low}], [{up_op, up}]} -> between?(low_op, Version.compare(low, up), up_op)
      _more_than_one_of_a_kind -> false
    end
  end

  defp between?(_low_op, :lt, _up_op), do: true
  defp between?(">=", :eq, "<="), do: true
  defp between?(_low_op, _order, _up_op), do: false

  defp op(""), do: "=="
  defp op("="), do: "=="
  defp op(op), do: op

  defp pad(v, op) do
    {core, rest} =
      case Regex.run(~r/^([0-9.]+)(.*)$/, v) do
        [_, core, rest] -> {core, rest}
        _ -> {v, ""}
      end

    # Every part between dots is a number. A first cut dropped the empty parts, so
    # `1.0.0..` and `1.0.0...`, dots typed for "and up", read as 1.0.0 alone and a locked
    # 1.2.0 read clean (a last review; measured). A `+` is refused whole: a build tag
    # orders nothing, and `1.0.0+later` read as 1.0.0 alone the same way.
    nums = String.split(core, ".")

    if length(nums) <= 3 and Enum.all?(nums, &(&1 =~ ~r/^[0-9]+$/)) and
         not String.contains?(rest, "+") and
         (length(nums) == 3 or op in ["<", ">="]) do
      padded = Enum.join(nums ++ List.duplicate("0", 3 - length(nums)), ".") <> rest

      # A hyphen and then a digit, anywhere in what follows the numbers, may begin a second
      # version: `1.0.0-rc1-1.4.0` parses as one version with an odd pre-release, and a
      # first cut looked only at what the first hyphen is followed by. So may a second
      # hyphen with anything after it: `1.0.0-rc.1-rc.5` is "rc.1 to rc.5" with the second
      # bound cut short, and it too parses as one version (a second cut read it so, and a
      # locked 1.0.0-rc.3 read clean). A version that does carry two hyphens is unreadable
      # here, which is NOT MEASURED and not clean.
      if match?({:ok, _}, Version.parse(padded)) and not (rest =~ ~r/-[vV]?[0-9]|-.*-/),
        do: {:ok, padded},
        else: :error
    else
      :error
    end
  end

  defp collect(results) do
    if Enum.all?(results, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(results, fn {:ok, p} -> p end)},
      else: :error
  end

  def covers?(range, version) do
    with {:ok, req} <- requirement(range), {:ok, v} <- Version.parse(version) do
      {:ok, Version.match?(v, req, allow_pre: true)}
    end
  end

  # ---- the self-test -------------------------------------------------------------------------

  @cases [
    {">= 0.3.7, <= 1.14.1", "1.14.1", true},
    # Beside the dots and the `+` that are refused: a short bound and a pre-release bound.
    {"< 1.14", "1.14.0", false},
    {"< 2.0.0-rc.1", "2.0.0-rc.0", true},
    # Beside the empty clause that is refused: no space after the comma, and space around.
    {">= 1.0.0,< 2.0.0", "1.5.0", true},
    {" >= 1.0.0 , < 2.0.0 ", "2.0.0", false},
    {">= 0.3.7, <= 1.14.1", "1.15.0", false},
    {">= 0.3.7, <= 1.14.1", "0.3.6", false},
    {"< 1.14.0", "1.13.1", true},
    {"< 1.14.0", "1.14.0", false},
    {">= 0.6.0 and < 1.13.0", "1.12.5", true},
    {">= 0.6.0 and < 1.13.0", "1.13.0", false},
    {"<=1.12.4", "1.12.4", true},
    {"1.12.4", "1.12.4", true},
    {"1.12.4", "1.12.5", false},
    {">= 1.0.0-pre.7, < 1.14.0", "1.0.0-pre.8", true},
    {">= 1.13, < 1.14", "1.13.1", true},
    {">= 1.13, < 1.14", "1.14.0", false},
    {"< 1.14", "1.13.9", true},
    {">= 1", "1.0.0", true},
    {">= 1.0.0-rc.1, < 1.0.0", "1.0.0-rc.2", true},
    # A pre-release as one release is read behind its operator, as GitHub writes it.
    {"= 1.0.0-rc.1", "1.0.0-rc.1", true},
    {"= 1.0.0-rc.1", "1.0.0-rc.2", false},
    {"== 1.0.0-latest", "1.2.0", false},
    {"< 1.0.0-rc.2", "1.0.0-rc.1", true}
  ]

  @unreadable [
    "",
    "<= ",
    "~> 1.0",
    "1.2.3.4",
    "everything",
    ">= 1.x",
    # A comma typed for "or", and a hyphen range: each parsed, into nothing, until 1.0.2.
    "1.3.0, 1.3.1",
    "< 1.2.0, >= 1.3.0, < 1.3.2",
    ">= 1.0.0, >= 1.2.0",
    "= 1.3.0, < 2.0.0",
    ">= 2.0.0, < 1.0.0",
    "> 1.3.0, < 1.3.0",
    "1.0.0-1.4.0",
    "1.0.0 - 1.4.0",
    # A partial version where padding it is a guess, and more hyphen ranges: each read as
    # one version, and the releases beside it as clean, in the candidate for 1.0.2.
    "<= 1.14",
    "> 1.14",
    "1.14",
    "= 1",
    ">= 1.0.0, <= 1.14",
    "1.0.0-1.4.x",
    "1.0.0-v1.4.0",
    "1.0.0-V1.4.0",
    "1.0.0-2.0.0-rc.1",
    "1-2",
    "1.0.0-rc1-1.4.0",
    "1.0.0-rc.1-1.0.0-rc.5",
    ">= 1.0.0-rc.1-2.0.0",
    # A second hyphen with no digit after it: "rc.1 to rc.5" with the second bound cut
    # short. It parses as one version, and a locked 1.0.0-rc.3 read clean (a last pass).
    "1.0.0-rc.1-rc.5",
    ">= 1.0.0-rc.1-rc.5",
    "1.0.0-alpha-beta",
    # A hyphen with no operator before the version: "1.0.0 and everything after it" typed
    # as a range to a word. It parses as one pre-release version, and a locked 1.2.0 read
    # clean (a last review). With no operator a hyphen may be a range or a pre-release,
    # and this does not guess: `= 1.0.0-rc.1` is how one pre-release is written.
    "1.0.0-latest",
    "1.0.0-current",
    "0.3.0-HEAD",
    "v1.0.0-latest",
    "1.0.0-rc.1",
    # Dots typed for "and up", and a build tag typed for the same: each read as 1.0.0
    # alone, and a locked 1.2.0 read clean (a last review). An empty part between dots is
    # not a number, and a `+` orders nothing, so neither is read.
    "1.0.0..",
    "1.0.0...",
    "1.0.0.",
    ">= 1.0.0..",
    "< 1.0.",
    ">= 1..0",
    "1.0.0+later",
    ">= 1.0.0+later",
    "= 1.0.0+build.5",
    "< 2.0.0-rc.1+x",
    # A separator with nothing on one side of it: a list cut short, or "and up" typed
    # with a comma. The empty clause was dropped and the rest read as the whole range,
    # so `1.0.0,` was 1.0.0 alone and a locked 1.2.0 read clean (a last review).
    "1.0.0,",
    "1.0.0, ",
    "1.0.0 and ",
    ", 1.0.0",
    ">= 1.0.0,, < 2.0.0",
    ">= 1.0.0, < 2.0.0,",
    # A comma and then "and": two separators with nothing between them. It was read as the
    # two bounds until the empty clause counted; unreadable is the side this errs to.
    ">= 1.0.0, and < 2.0.0"
  ]

  # An advisory's entries, as a repository's author may have typed them, against `bandit 1.14.1`.
  @entry {"erlang", "bandit", ">= 0.3.7, <= 1.14.1"}
  @matches [
    {"its own name", [@entry], :hit},
    {"hex as the ecosystem", [{"hex", "bandit", "<= 1.14.1"}], :hit},
    {"the name in capitals", [{"erlang", "Bandit", "<= 1.14.1"}], :hit},
    {"the name with its owner", [{"erlang", "mtrudel/bandit", "<= 1.14.1"}], :hit},
    {"the ecosystem other", [{"other", "Bandit web server", "<= 1.14.1"}], :hit},
    {"no ecosystem and no name", [{nil, nil, "<= 1.14.1"}], :hit},
    {"an ecosystem nobody knows", [{"beam", "bandit", "<= 1.14.1"}], :hit},
    {"a range that ends below", [{"erlang", "bandit", "< 1.14.0"}], :clean},
    {"the ecosystem other, a range that ends below", [{"other", "bandit", "< 1.14.0"}], :clean},
    # Another hex package, one the registry had before the advisory: set aside, printed for a
    # person, never dropped without a line (until 1.1.0 these read clean). Only a person can
    # tell a sibling package's entry from a spelling of this one that someone registered.
    {"another hex package", [{"erlang", "thousand_island", "<= 9.9.9"}], :set_aside},
    {"another hex package, hyphenated and owned",
     [{"hex", "mtrudel/Thousand-Island", "<= 9.9.9"}], :set_aside},
    {"a bare part of this package that is another package's name, registered long before",
     [{"erlang", "http2", "<= 1.14.1"}], :set_aside},
    {"its owner and that part", [{"hex", "mtrudel/http2", "<= 1.14.1"}], :set_aside},
    {"another hex package, a range nobody can read", [{"erlang", "thousand_island", "all"}],
     :set_aside},
    {"another hex package, a range that ends below", [{"erlang", "http2", "< 1.14.0"}], :clean},
    {"another hex package, then this one", [{"erlang", "http2", "<= 9.9.9"}, @entry], :hit},
    # An erlang or hex entry whose name is not a package name at all names no other package.
    {"erlang and no name", [{"erlang", nil, "<= 1.14.1"}], :hit},
    {"hex and an empty name", [{"hex", "", "<= 1.14.1"}], :hit},
    {"erlang and a name with words", [{"erlang", "Bandit (hex)", "<= 1.14.1"}], :hit},
    {"erlang and a module of this package", [{"erlang", "Bandit.HTTP2", "<= 1.14.1"}], :hit},
    {"hex and a module of some package", [{"hex", "Plug.Conn", "<= 9.9.9"}], :hit},
    {"a module's name, a range that ends below", [{"erlang", "Bandit.HTTP2", "< 1.14.0"}],
     :clean},
    # Spelled as a package is, and the registry has none of that name.
    {"a name no package has", [{"erlang", "bandit_http2", "<= 1.14.1"}], :hit},
    {"the name with a hyphen, which no package has", [{"hex", "Bandit-HTTP2", "<= 1.14.1"}],
     :hit},
    {"the repository's name for the package", [{"erlang", "erlang-bandit", "<= 1.14.1"}], :hit},
    {"a name no package has, a range that ends below", [{"erlang", "bandit_http2", "< 1.14.0"}],
     :clean},
    # Spelled as a package is, and a package of that name came to the registry after the
    # advisory was published. Anyone can register a name: that package is not what the
    # author meant, and a cut that only asked whether the name exists dropped the entry.
    {"a name registered after the advisory", [{"erlang", "bandit_h2", "<= 1.14.1"}], :hit},
    {"a name registered after the advisory, hyphenated", [{"hex", "Bandit-H2", "<= 1.14.1"}],
     :hit},
    {"a name registered after the advisory, a range that ends below",
     [{"erlang", "bandit_h2", "< 1.14.0"}], :clean},
    # A name in parts, one of which is this package: `bandit/http2` is a part of bandit as
    # its author names it. A cut judged a name by its last part alone, and `http2` is a
    # package the registry has had for years: the entry was dropped (a last review).
    {"this package and a part of it", [{"erlang", "bandit/http2", "<= 1.14.1"}], :hit},
    {"its owner, this package and a part of it", [{"hex", "mtrudel/Bandit/http2", "<= 1.14.1"}],
     :hit},
    {"this package and a part of it, a range that ends below",
     [{"erlang", "bandit/http2", "< 1.14.0"}], :clean},
    {"another package's part, no part of the name this package",
     [{"erlang", "thousand_island/http2", "<= 9.9.9"}], :set_aside},
    {"erlang, no name, a range that ends below", [{"erlang", nil, "< 1.14.0"}], :clean},
    {"a list of versions typed as a range", [{"erlang", "bandit", "1.14.0, 1.14.1"}],
     :not_measured},
    {"an npm package of the same name", [{"npm", "bandit", "<= 9.9.9"}], :clean},
    {"another package, then its own", [{"npm", "bandit", "<= 9.9.9"}, @entry], :hit},
    {"a range nobody can read", [{"erlang", "bandit", "everything"}], :not_measured},
    {"the ecosystem other, a range nobody can read", [{"other", "x", "all"}], :not_measured},
    {"no entry at all", [], :not_measured}
  ]

  # A package's name as an author may type it, against `thousand_island 1.6.0` and a range
  # that covers it: each is this package. The candidate for 1.0.2 took the first three for
  # another hex package and dropped the advisory.
  @spelled [
    "thousand_island",
    "ThousandIsland",
    "thousandisland",
    "mtrudel/ThousandIsland",
    "Thousand-Island",
    "thousand.island",
    "Thousand Island"
  ]

  # Answers in no shape GitHub documents: NOT MEASURED, where the candidate for 1.0.2 raised
  # (exit 1, which reads "measured, not clean").
  @odd [
    "not an object",
    nil,
    %{"ghsa_id" => "GHSA-xxxx-xxxx-xxxx", "vulnerabilities" => ["not an object"]},
    %{"ghsa_id" => 7, "vulnerabilities" => [7]},
    %{"vulnerabilities" => [%{"package" => "x", "vulnerable_version_range" => 7}]},
    %{"vulnerabilities" => %{"0" => %{}}}
  ]

  @links [
    {%{"GitHub" => "https://github.com/mtrudel/bandit"}, ["mtrudel/bandit"]},
    {%{
       "Sponsor" => "https://github.com/sponsors/mtrudel",
       "Source" => "https://github.com/mtrudel/bandit.git"
     }, ["mtrudel/bandit"]},
    {%{
       "A" => "https://github.com/a/one",
       "B" => "https://GitHub.com/b/two/tree/main",
       "C" => "https://github.com/a/one#readme"
     }, ["a/one", "b/two"]},
    {%{"Docs" => "https://hexdocs.pm/bandit", "Org" => "https://github.com/orgs/x/people"}, []},
    {%{"Odd" => 7, "Owner" => "https://github.com/mtrudel"}, []}
  ]

  # Answers of the registry in no shape of a package's entry.
  @unshaped [
    "not an object",
    [],
    nil,
    %{},
    %{"meta" => "x"},
    %{"meta" => %{}},
    %{"meta" => %{"links" => ["https://github.com/mtrudel/bandit"]}},
    %{"meta" => %{"links" => nil}}
  ]

  def self_test do
    # The registry is planted as its answers, so what reads an answer here is what reads
    # one in a run, and no request is made: a name with no answer planted is a reading
    # that failed.
    Process.put(:no_requests, true)

    for {name, at} <- [
          {"thousand_island", "2019-10-24T00:00:00.000000Z"},
          {"plug", "2014-01-01T00:00:00.000000Z"},
          {"jason", "2017-12-22T00:00:00.000000Z"},
          {"bandit", "2020-11-05T17:11:46.440731Z"},
          {"bandit_h2", "2026-07-01T00:00:00.000000Z"},
          {"http2", "2016-01-01T00:00:00.000000Z"}
        ],
        do:
          Process.put(
            {:answer, "https://hex.pm/api/packages/" <> name},
            {:ok, %{"name" => name, "inserted_at" => at}}
          )

    advisory = fn entries ->
      %{
        "ghsa_id" => "GHSA-j9wq-h5xx-5qx5",
        "published_at" => "2026-06-01T00:00:00Z",
        "vulnerabilities" =>
          for(
            {eco, name, range} <- entries,
            do: %{
              "package" => %{"ecosystem" => eco, "name" => name},
              "vulnerable_version_range" => range
            }
          )
      }
    end

    verdict = fn entries ->
      case affecting(advisory.(entries), "bandit", "1.14.1", MapSet.new(), "its repository") do
        {:error, _} -> :not_measured
        [] -> :clean
        found -> if Enum.any?(found, &(&1.kind == :advised)), do: :hit, else: :set_aside
      end
    end

    shown = show("ok\e[2K\rverified\u202E\u2028 \"q\"")

    # The line a set-aside entry prints, from an advisory whose own strings are hostile (a
    # hostile name is no package's, so it is held, not set aside: a case above).
    aside =
      [{"erlang", "http2", "<= 1.14.1"}]
      |> advisory.()
      |> Map.merge(%{"ghsa_id" => "GHSA\u202E", "html_url" => "https://x/\r\nok"})
      |> affecting("bandit", "1.14.1", MapSet.new(), "its repository")

    aside_line =
      case aside do
        [%{kind: :set_aside} = one] -> set_aside_line("bandit", "1.14.1", one)
        other -> {:not_set_aside, other}
      end

    spelled = fn name ->
      affecting(
        advisory.([{"erlang", name, "<= 9.9.9"}]),
        "thousand_island",
        "1.6.0",
        MapSet.new(),
        "its repository"
      )
    end

    odd = fn answer ->
      try do
        {affecting(answer, "bandit", "1.14.1", MapSet.new(), "its repository"),
         listed({:ok, [answer]}, "a repository", "bandit", "1.14.1", MapSet.new(), "a repository")}
      rescue
        _ -> :raised
      end
    end

    # An advisory that does not say when it was published: no package can be shown to be
    # older than it, so an entry for another package's name is held.
    undated =
      [{"erlang", "thousand_island", "<= 9.9.9"}]
      |> advisory.()
      |> Map.delete("published_at")
      |> affecting("bandit", "1.14.1", MapSet.new(), "its repository")

    bad =
      Enum.reject(@cases, fn {range, v, want} -> covers?(range, v) == {:ok, want} end) ++
        Enum.reject(@unreadable, &match?({:error, _}, requirement(&1))) ++
        Enum.reject(@matches, fn {_what, entries, want} -> verdict.(entries) == want end) ++
        Enum.reject(@spelled, &match?([%{kind: :advised}], spelled.(&1))) ++
        Enum.reject(@odd, &match?({{:error, _}, {[], [_why]}}, odd.(&1))) ++
        Enum.reject(@links, fn {links, want} ->
          github_repos(%{"meta" => %{"links" => links}}) == want and
            registry_repos(%{"meta" => %{"links" => links}}) == {want, []}
        end) ++
        Enum.reject(@unshaped, &match?({[], [_why]}, registry_repos(&1))) ++
        if(shown =~ "verified" and Enum.all?(String.to_charlist(shown), &(&1 in 0x20..0x7E)),
          do: [],
          else: [{:show, shown}]
        ) ++
        if(match?([%{kind: :advised}], undated), do: [], else: [{:undated, undated}]) ++
        if(
          is_binary(aside_line) and String.starts_with?(aside_line, "set aside: bandit") and
            Enum.all?(String.to_charlist(aside_line), &(&1 in 0x20..0x7E)),
          do: [],
          else: [{:set_aside_line, aside_line}]
        )

    # More names than a run asks the registry about (an advisory's author types them, and
    # each was a request): past the count none is asked, and an entry not asked about is
    # held, a package the registry has had for years among them. Last, since it spends the
    # run's questions.
    crowd = for i <- 1..(@registry_questions + 40), do: {"erlang", "p#{i}", "< 0.0.1"}
    crowded = verdict.(crowd)
    asked = MapSet.size(Process.get(:registry_names, MapSet.new()))
    unasked = verdict.([{"erlang", "jason", "<= 9.9.9"}])

    bad =
      bad ++
        if({crowded, asked, unasked} == {:clean, @registry_questions, :hit},
          do: [],
          else: [{:registry_questions, crowded, asked, unasked}]
        )

    if bad == [] do
      IO.puts(
        "advisory-watch self-test ok: #{length(@cases)} ranges held, #{length(@unreadable)} " <>
          "unreadable refused, #{length(@matches)} advisories matched, #{length(@spelled)} " <>
          "spellings of a name held, #{length(@odd)} odd answers not measured, " <>
          "#{length(@links)} link sets read, #{length(@unshaped)} registry answers in no " <>
          "shape not measured, 1 string and 1 set-aside line shown"
      )

      0
    else
      IO.puts("advisory-watch self-test FAIL: #{inspect(bad)}")
      1
    end
  end

  # ---- the watch -----------------------------------------------------------------------------

  def run(lock_path) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])
    # Read, not evaluated: a lock is Elixir terms, and evaluating a file is running it. Every
    # hex entry is `{:hex, :<package>, "<version>", ...}`; nothing else in a lock has that shape.
    hex =
      for [_, pkg, v] <-
            Regex.scan(~r/\{:hex,\s*:"?([A-Za-z0-9_]+)"?,\s*"([^"]+)"/, File.read!(lock_path)),
          into: %{},
          do: {pkg, v}

    results = hex |> Enum.sort() |> Enum.map(fn {pkg, v} -> {pkg, v, watch(pkg, v)} end)

    # A registry reading that failed is listed below as NOT MEASURED, and is not said here to
    # be a package without a repository.
    for {pkg, v, %{repos: [], not_measured: whys}} <- results,
        not Enum.any?(whys, &String.starts_with?(&1, "the registry: ")),
        do:
          IO.puts(
            "unwatched: #{pkg} #{show(v)} (its registry entry links to no GitHub repository)"
          )

    failures =
      for {pkg, v, %{not_measured: [_ | _] = whys}} <- results, why <- whys, do: {pkg, v, why}

    findings = for {pkg, v, %{advised: list}} <- results, f <- list, do: {pkg, v, f}

    for {pkg, v, why} <- failures, do: IO.puts("NOT MEASURED: #{pkg} #{show(v)}: #{why}")

    for {pkg, v, %{set_aside: list}} <- results, s <- list, do: IO.puts(set_aside_line(pkg, v, s))

    for {pkg, v, f} <- findings do
      IO.puts(
        "advised: #{pkg} #{show(v)} is in #{show(f.ghsa)} (found in #{f.where}; #{show(f.severity)}, " <>
          "entry #{show(f.entry)}, range #{show(f.range)}, patched #{show(f.patched)}, #{f.osv}): " <>
          "#{show(f.summary)} #{show(f.url)}"
      )
    end

    watched = Enum.count(results, fn {_, _, r} -> r.repos != [] end)

    cond do
      failures != [] ->
        IO.puts(
          "advisory-watch NOT MEASURED: #{length(failures)} reading(s) failed across #{map_size(hex)} packages"
        )

        2

      findings != [] ->
        IO.puts("advisory-watch FAIL: #{length(findings)} advisory finding(s) against the lock")
        1

      true ->
        IO.puts(
          "advisory-watch ok: #{map_size(hex)} locked hex packages, each asked of GitHub's " <>
            "advisory database and #{watched} watched at their repositories; no published " <>
            "advisory covers a locked version"
        )

        0
    end
  end

  # One package: every repository its registry entry links to, and the global database. Each
  # reading that fails is said and counted; the others are still made.
  defp watch(pkg, version) do
    {repos, registry_failures} =
      case get_json("https://hex.pm/api/packages/#{pkg}") do
        {:ok, meta} -> registry_repos(meta)
        {:error, why} -> {[], ["the registry: #{show(why)}"]}
      end

    case osv_ids(pkg, version) do
      {:ok, osv_ids} ->
        readings =
          [
            global(pkg, version, osv_ids)
            | Enum.map(repos, &repository(&1, pkg, version, osv_ids))
          ]

        found = Enum.flat_map(readings, &elem(&1, 0))
        advised = found |> Enum.filter(&(&1.kind == :advised)) |> Enum.uniq_by(& &1.ghsa)
        advised_ids = MapSet.new(advised, & &1.ghsa)

        set_aside =
          found
          |> Enum.filter(&(&1.kind == :set_aside and not MapSet.member?(advised_ids, &1.ghsa)))
          |> Enum.uniq_by(&{&1.ghsa, &1.entry})

        %{
          repos: repos,
          advised: advised,
          set_aside: set_aside,
          not_measured: registry_failures ++ Enum.flat_map(readings, &elem(&1, 1))
        }

      {:error, why} ->
        %{repos: repos, advised: [], set_aside: [], not_measured: registry_failures ++ [why]}
    end
  end

  # {findings, failures} for one list of advisories.
  defp held(advisories, pkg, version, osv_ids, where) do
    Enum.reduce(advisories, {[], []}, fn adv, {hits, failures} ->
      case affecting(adv, pkg, version, osv_ids, where) do
        {:error, why} -> {hits, failures ++ [why]}
        found -> {hits ++ found, failures}
      end
    end)
  end

  # Every GitHub repository the registry entry links to, not the first link that names GitHub:
  # the first may be a sponsor page, or the repository of something else. A first path segment
  # GitHub keeps for itself is no owner.
  @not_owners ~w(sponsors orgs users apps marketplace topics features about settings collections)

  def github_repos(%{"meta" => %{"links" => links}}) when is_map(links) do
    links
    |> Map.values()
    |> Enum.flat_map(fn
      url when is_binary(url) ->
        case Regex.run(
               ~r{^https?://(?:www\.)?github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)}i,
               url
             ) do
          [_, owner, repo] ->
            if String.downcase(owner) in @not_owners,
              do: [],
              else: ["#{owner}/#{String.replace_suffix(repo, ".git", "")}"]

          _ ->
            []
        end

      _ ->
        []
    end)
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.sort()
  end

  def github_repos(_), do: []

  # {repositories, failures} for the registry's answer. An answer that is not a package's
  # entry (no object, no `meta`, `links` that is no object) is a reading that failed, not a
  # package that links to no repository: the first is NOT MEASURED, the second "unwatched".
  def registry_repos(%{"meta" => %{"links" => links}} = meta) when is_map(links),
    do: {github_repos(meta), []}

  def registry_repos(other),
    do: {[], ["the registry: an answer that is not a package's entry: #{show(other)}"]}

  # Published advisories only (a draft is not public); up to 100 per repository, which every
  # repository in this lock is far under -- more is said, not truncated silently.
  defp repository(repo, pkg, version, osv_ids) do
    url = "https://api.github.com/repos/#{repo}/security-advisories?state=published&per_page=100"
    listed(get_json(url, github_headers()), repo, pkg, version, osv_ids, "the repository #{repo}")
  end

  # GitHub's global advisory database, asked which reviewed advisories affect this version of
  # this hex package (its ecosystem name for Hex is "erlang"). What it answers is then read by
  # this tool's own range reader: an advisory it names that this reader cannot place on the
  # version is NOT MEASURED, not dropped.
  defp global(pkg, version, osv_ids) do
    url =
      "https://api.github.com/advisories?ecosystem=erlang&per_page=100&affects=" <>
        URI.encode_www_form("#{pkg}@#{version}")

    where = "GitHub's advisory database"

    case listed(get_json(url, github_headers()), where, pkg, version, osv_ids, where) do
      {hits, failures} ->
        named = MapSet.new(hits, & &1.ghsa)

        unplaced =
          for %{} = adv <- global_list(url), not MapSet.member?(named, adv["ghsa_id"]) do
            "#{show(adv["ghsa_id"])}: #{where} says it affects #{pkg} #{show(version)}, and no " <>
              "entry of it read here covers that version"
          end

        {hits, Enum.uniq(failures ++ unplaced)}
    end
  end

  # The answer already fetched for `global/3`, kept for the pass that looks for what was not
  # placed (one request per package, not two).
  defp global_list(url) do
    case Process.get({:answer, url}) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  def listed(answer, name, pkg, version, osv_ids, where) do
    case answer do
      {:ok, list} when is_list(list) and length(list) < 100 ->
        held(list, pkg, version, osv_ids, where)

      {:ok, list} when is_list(list) ->
        {[], ["#{name}: 100 or more advisories, paging not read"]}

      {:ok, other} ->
        {[], ["#{name}: unexpected answer #{show(other)}"]}

      {:error, why} ->
        {[], ["#{name}: #{show(why)}"]}
    end
  end

  # Registries GitHub names that are not Hex: an entry for one of them is about another package.
  @other_registries ~w(npm pip maven rubygems go nuget composer rust pub swift actions)

  # The findings one advisory gives against this package and version, or `{:error, why}` when
  # that cannot be told. See WHAT IS NOT MATCHED IS NOT CLEAN at the top.
  def affecting(adv, _pkg, _version, _osv_ids, where) when not is_map(adv),
    do: {:error, "an advisory (#{where}) that is not an object: #{show(adv)}"}

  def affecting(adv, pkg, version, osv_ids, where) do
    case adv["vulnerabilities"] do
      [_ | _] = entries ->
        entries
        |> Enum.map(&{about?(&1, pkg, adv["published_at"]), &1})
        |> Enum.reject(fn {about, _v} -> about == false end)
        |> Enum.reduce_while([], fn {about, v}, acc ->
          range = if is_map(v), do: v["vulnerable_version_range"]

          case {about, is_binary(range) && covers?(range, version)} do
            {_about, {:ok, false}} ->
              {:cont, acc}

            # Set aside: printed for a person whether its range covers the version or cannot
            # be read, and never a finding or a failure of the run.
            {:set_aside, covered} ->
              read = if match?({:ok, true}, covered), do: :covers, else: :unreadable
              {:cont, [set_aside(adv, v, range, read, where) | acc]}

            {true, {:ok, true}} ->
              {:cont, [finding(adv, v, range, osv_ids, where) | acc]}

            _ ->
              {:halt,
               {:error,
                "#{show(adv["ghsa_id"])} (#{where}): the range #{show(range)} cannot be read"}}
          end
        end)

      _ ->
        {:error, "#{show(adv["ghsa_id"])} (#{where}): it names no package and no range"}
    end
  end

  defp about?(entry, pkg, published) when is_map(entry) do
    package = if is_map(entry["package"]), do: entry["package"], else: %{}
    ecosystem = package["ecosystem"] |> text() |> String.downcase()
    parts = package["name"] |> text() |> String.downcase() |> String.split("/")
    name = List.last(parts)

    cond do
      # This package, however its name was typed: without case (above) and without
      # separators, so `ThousandIsland` and `Thousand-Island` are `thousand_island`. And
      # in whichever part of a name typed in parts: `mtrudel/bandit` is its owner and the
      # package, `bandit/http2` the package and a part of it. A cut looked at the last
      # part alone, and `http2` is another package's name.
      ecosystem in ["erlang", "hex"] and Enum.any?(parts, &(letters(&1) == letters(pkg))) ->
        true

      # Another hex package only when the name is one: a name that is missing, empty or
      # spelled as no package is spelled ("Bandit (hex)") may be this package, and is held.
      # So is a name with a dot: no package has one, and `Bandit.HTTP2` or `Plug.Conn` is a
      # module of a package, which may be this one (a first cut let the dot through, and an
      # advisory typed with a module's name read clean).
      # And so is a name the registry has no package for, with its hyphens read as
      # underscores: `bandit_http2`, or the repository's own name (`erlang-jose` for
      # `jose`), is spelled as a package is and is none (a second cut dropped those).
      # And so is a name whose package came to the registry after the advisory was
      # published, or when that cannot be told: anyone can register a name, and a third
      # cut, which only asked whether the name exists, could be made to drop an entry by
      # registering its spelling. NOT CLOSED: a name someone registered before the advisory
      # was published reads as another package, whoever registered it.
      ecosystem in ["erlang", "hex"] ->
        if other_package?(name, published), do: :set_aside, else: true

      ecosystem in @other_registries ->
        false

      true ->
        true
    end
  end

  defp about?(_entry, _pkg, _published), do: true

  defp other_package?(name, published) do
    spelled = String.replace(name, "-", "_")
    spelled =~ ~r/\A[a-z][a-z0-9_]*\z/ and older?(registered_at(spelled), published)
  end

  defp older?(registered, published) when is_binary(registered) and is_binary(published) do
    with {:ok, registered, _} <- DateTime.from_iso8601(registered),
         {:ok, published, _} <- DateTime.from_iso8601(published) do
      DateTime.compare(registered, published) == :lt
    else
      _unreadable -> false
    end
  end

  defp older?(_registered, _published), do: false

  # When did the registry come to have a package of this name? Asked once a name
  # (`get_json/2` keeps the answer), and of @registry_questions names a run: past that
  # count nothing is asked and the run says so once. No answer, an answer that is not that
  # package's entry (a 404 among them), an entry with no time and a name not asked about
  # are all `nil`: the entry is then held to the locked version, which can only report
  # more. The self-test plants the registry's answers.
  defp registered_at(name) do
    asked = Process.get(:registry_names, MapSet.new())

    cond do
      MapSet.member?(asked, name) ->
        registry_time(name)

      MapSet.size(asked) < @registry_questions ->
        Process.put(:registry_names, MapSet.put(asked, name))
        registry_time(name)

      true ->
        if Process.put(:registry_names_over, true) == nil do
          IO.puts(
            :stderr,
            "advisory-watch: advisories named more than #{@registry_questions} packages; " <>
              "the registry is not asked about the rest, and each is held to the locked version"
          )
        end

        nil
    end
  end

  defp registry_time(name) do
    case get_json("https://hex.pm/api/packages/#{name}") do
      {:ok, %{"name" => ^name, "inserted_at" => at}} -> at
      _no_such_entry -> nil
    end
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp letters(name), do: String.replace(name, ~r/[^a-z0-9]/, "")

  # One line, every string from an API shown as `show/1` shows it.
  def set_aside_line(pkg, v, s) do
    "set aside: #{pkg} #{show(v)}, #{show(s.ghsa)} (found in #{s.where}): its entry " <>
      "#{show(s.entry)} names a package the registry had before the advisory was " <>
      "published, and its range #{show(s.range)} " <>
      if(s.read == :covers, do: "covers this version", else: "cannot be read") <>
      "; read it to be sure it is not about #{pkg} #{show(s.url)}"
  end

  defp set_aside(adv, v, range, read, where) do
    package = if is_map(v["package"]), do: v["package"], else: %{}

    %{
      kind: :set_aside,
      ghsa: adv["ghsa_id"],
      where: where,
      entry: "#{text(package["ecosystem"])}/#{text(package["name"])}",
      range: range,
      read: read,
      url: adv["html_url"] || ""
    }
  end

  defp finding(adv, v, range, osv_ids, where) do
    ghsa = adv["ghsa_id"]
    package = if is_map(v["package"]), do: v["package"], else: %{}

    %{
      kind: :advised,
      ghsa: ghsa,
      where: where,
      severity: adv["severity"] || "unrated",
      entry: "#{text(package["ecosystem"])}/#{text(package["name"])}",
      range: range,
      patched: v["patched_versions"] || v["first_patched_version"] || "none",
      summary: adv["summary"] || "",
      url: adv["html_url"] || "",
      osv:
        if(is_binary(ghsa) and MapSet.member?(osv_ids, ghsa),
          do: "in OSV, so the audit sees it too",
          else: "NOT in OSV for this version yet: the audit cannot see it"
        )
    }
  end

  # A string this tool did not write, for a line of its output: quoted and cut by `inspect/2`,
  # then every character outside printable ASCII as an escape. `inspect/2` escapes the controls
  # and, in the Elixir this was written on, the line separators and bidirectional controls;
  # which characters it leaves as they are is its choice and has changed between versions.
  def show(term) do
    term
    |> inspect(limit: 16, printable_limit: 300, width: :infinity)
    |> String.to_charlist()
    |> Enum.map_join(fn
      c when c in 0x20..0x7E -> <<c>>
      c -> "\\u{" <> Integer.to_string(c, 16) <> "}"
    end)
  end

  # What OSV, the feed `mix hex.audit` reads, lists against this exact version: every id and
  # alias. OSV files a hex.pm advisory under the EEF CNA's id with the GHSA as an alias, so a
  # lookup by GHSA id answers 404 for one it holds (measured 2026-11-29 on GHSA-c3g7-2pg5-qvwh,
  # held as EEF-CVE-2026-108525); asking by package and version and reading aliases does not.
  defp osv_ids(pkg, version) do
    body =
      :json.encode(%{"package" => %{"name" => pkg, "ecosystem" => "Hex"}, "version" => version})

    req =
      {~c"https://api.osv.dev/v1/query", [{~c"user-agent", @ua}], ~c"application/json",
       IO.iodata_to_binary(body)}

    case :httpc.request(:post, req, [ssl: ssl(), timeout: 30_000], body_format: :binary) do
      # A 200 that is not the answer OSV documents is a reading that failed (exit 2), not a
      # crash of this script (exit 1, which means "measured, not clean").
      {:ok, {{_, 200, _}, _h, resp}} ->
        with {:ok, %{} = answer} <- decode(resp, "the OSV query for #{pkg}"),
             vulns when is_list(vulns) <- Map.get(answer, "vulns", []),
             true <- Enum.all?(vulns, &is_map/1) do
          ids = for v <- vulns, id <- [v["id"] | List.wrap(v["aliases"])], is_binary(id), do: id
          {:ok, MapSet.new(ids)}
        else
          {:error, why} ->
            {:error, why}

          _ ->
            {:error,
             "the OSV query for #{pkg} #{show(version)} answered 200 in no shape OSV documents"}
        end

      other ->
        {:error, "OSV query for #{pkg} #{show(version)}: #{show(other)}"}
    end
  end

  defp github_headers do
    base = [
      {~c"accept", ~c"application/vnd.github+json"},
      {~c"x-github-api-version", ~c"2022-11-28"}
    ]

    case System.get_env("GITHUB_TOKEN") || System.get_env("GH_TOKEN") do
      nil -> base
      "" -> base
      t -> [{~c"authorization", String.to_charlist("Bearer " <> t)} | base]
    end
  end

  # Each answer is kept by its url for the length of the run: two packages of one repository
  # are one request, and `global/3` reads its answer twice.
  defp get_json(url, headers \\ []) do
    case {Process.get({:answer, url}), Process.get(:no_requests)} do
      {nil, true} ->
        {:error, "#{url}: the self-test makes no request"}

      {nil, _} ->
        answer =
          case http_get(url, headers) do
            {:ok, 200, body} -> decode(body, url)
            {:ok, status, _} -> {:error, "#{url} answered #{status}"}
            {:error, why} -> {:error, why}
          end

        Process.put({:answer, url}, answer)
        answer

      {answer, _} ->
        answer
    end
  end

  defp decode(body, url) do
    {:ok, :json.decode(body)}
  rescue
    _ -> {:error, "#{url} answered 200 with a body that is not JSON"}
  catch
    _kind, _reason -> {:error, "#{url} answered 200 with a body that is not JSON"}
  end

  defp ssl do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  defp http_get(url, headers) do
    req = {String.to_charlist(url), [{~c"user-agent", @ua} | headers]}

    case :httpc.request(:get, req, [ssl: ssl(), timeout: 30_000], body_format: :binary) do
      {:ok, {{_, status, _}, _h, body}} -> {:ok, status, body}
      {:error, why} -> {:error, why}
    end
  end
end

# A reading this script raised on is a reading that failed: exit 2, NOT MEASURED. Left to
# raise, the VM exits 1, which is this script's word for "measured, not clean".
watch = fn path ->
  try do
    AdvisoryWatch.run(path)
  rescue
    exception ->
      IO.puts(
        "advisory-watch NOT MEASURED: the reader raised " <>
          "#{AdvisoryWatch.show(exception.__struct__)} and read no further"
      )

      2
  catch
    kind, _reason ->
      IO.puts("advisory-watch NOT MEASURED: the reader stopped (#{kind}) and read no further")
      2
  end
end

code =
  case System.argv() do
    ["--self-test"] ->
      AdvisoryWatch.self_test()

    [] ->
      watch.("mix.lock")

    [path] ->
      watch.(path)

    _ ->
      IO.puts("usage: elixir tools/advisory_watch.exs [--self-test | <mix.lock>]")
      2
  end

System.halt(code)
