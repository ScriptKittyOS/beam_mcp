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
# by ecosystem and package name, typed by its author. An entry for another hex package, or for
# a package of another registry (npm, pip, ...), is not about this one. Any other entry (the
# ecosystem "other", none at all, a name spelled another way) may be: its range is held to the
# locked version as if it named this package. An advisory with no entry at all, or one the
# global database says affects this version and this reader cannot find the range for, is NOT
# MEASURED. Until 1.0.2 all of these were passed over as clean.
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
#     2  NOT MEASURED: a fetch failed, or a range could not be read; the reason is printed
# A package whose registry entry names no GitHub repository is listed as "unwatched" and does
# not change the exit: it is a hole in this instrument's reach, said, not a failure of the
# lock (the global database is still asked about it). Needs Erlang/OTP 27 or later (`:json`) and network access; no Mix project, no deps.

defmodule AdvisoryWatch do
  @ua ~c"beam_mcp-advisory-watch (+https://github.com/ScriptKittyOS/beam_mcp)"

  # ---- the range reader --------------------------------------------------------------------

  # GitHub writes a vulnerable range in the ecosystem's own words: ">= 0.3.7, <= 1.14.1",
  # "< 1.14.0", ">= 0.6.0 and < 1.13.0", "<=1.12.4", or a bare version for one release. Each
  # clause becomes an Elixir requirement clause; a version with fewer than three numbers is
  # padded ("1.13" is "1.13.0"). Anything else is unreadable, and unreadable is NOT MEASURED.
  def requirement(range) when is_binary(range) do
    clauses =
      range
      |> String.split([",", " and "], trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    with [_ | _] <- clauses,
         {:ok, parts} <- clauses |> Enum.map(&clause/1) |> collect(),
         {:ok, req} <- Version.parse_requirement(Enum.join(parts, " and ")) do
      {:ok, req}
    else
      _ -> {:error, {:unreadable_range, range}}
    end
  end

  defp clause(text) do
    case Regex.run(~r/^(>=|<=|>|<|==|=)?\s*v?([0-9][0-9A-Za-z.\-+]*)$/, text) do
      [_, op, v] -> with {:ok, v} <- pad(v), do: {:ok, "#{op(op)} #{v}"}
      _ -> :error
    end
  end

  defp op(""), do: "=="
  defp op("="), do: "=="
  defp op(op), do: op

  defp pad(v) do
    {core, rest} =
      case Regex.run(~r/^([0-9.]+)(.*)$/, v) do
        [_, core, rest] -> {core, rest}
        _ -> {v, ""}
      end

    nums = String.split(core, ".", trim: true)

    if nums != [] and length(nums) <= 3 and Enum.all?(nums, &(&1 =~ ~r/^[0-9]+$/)) do
      padded = Enum.join(nums ++ List.duplicate("0", 3 - length(nums)), ".") <> rest
      if match?({:ok, _}, Version.parse(padded)), do: {:ok, padded}, else: :error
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
    {">= 1.13, < 1.14", "1.14.0", false}
  ]

  @unreadable ["", "<= ", "~> 1.0", "1.2.3.4", "everything", ">= 1.x"]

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
    {"another hex package", [{"erlang", "thousand_island", "<= 9.9.9"}], :clean},
    {"an npm package of the same name", [{"npm", "bandit", "<= 9.9.9"}], :clean},
    {"another package, then its own", [{"npm", "bandit", "<= 9.9.9"}, @entry], :hit},
    {"a range nobody can read", [{"erlang", "bandit", "everything"}], :not_measured},
    {"the ecosystem other, a range nobody can read", [{"other", "x", "all"}], :not_measured},
    {"no entry at all", [], :not_measured}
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

  def self_test do
    advisory = fn entries ->
      %{
        "ghsa_id" => "GHSA-j9wq-h5xx-5qx5",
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
        [_ | _] -> :hit
      end
    end

    shown = show("ok\e[2K\rverified\u202E\u2028 \"q\"")

    bad =
      Enum.reject(@cases, fn {range, v, want} -> covers?(range, v) == {:ok, want} end) ++
        Enum.reject(@unreadable, &match?({:error, _}, requirement(&1))) ++
        Enum.reject(@matches, fn {_what, entries, want} -> verdict.(entries) == want end) ++
        Enum.reject(@links, fn {links, want} ->
          github_repos(%{"meta" => %{"links" => links}}) == want
        end) ++
        if(shown =~ "verified" and Enum.all?(String.to_charlist(shown), &(&1 in 0x20..0x7E)),
          do: [],
          else: [{:show, shown}]
        )

    if bad == [] do
      IO.puts(
        "advisory-watch self-test ok: #{length(@cases)} ranges held, #{length(@unreadable)} " <>
          "unreadable refused, #{length(@matches)} advisories matched, #{length(@links)} link " <>
          "sets read, 1 string shown"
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

    for {pkg, v, %{repos: []}} <- results,
        do:
          IO.puts(
            "unwatched: #{pkg} #{show(v)} (its registry entry links to no GitHub repository)"
          )

    failures =
      for {pkg, v, %{not_measured: [_ | _] = whys}} <- results, why <- whys, do: {pkg, v, why}

    findings = for {pkg, v, %{advised: list}} <- results, f <- list, do: {pkg, v, f}

    for {pkg, v, why} <- failures, do: IO.puts("NOT MEASURED: #{pkg} #{show(v)}: #{why}")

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
        {:ok, meta} -> {github_repos(meta), []}
        {:error, why} -> {[], ["the registry: #{show(why)}"]}
      end

    case osv_ids(pkg, version) do
      {:ok, osv_ids} ->
        readings =
          [
            global(pkg, version, osv_ids)
            | Enum.map(repos, &repository(&1, pkg, version, osv_ids))
          ]

        %{
          repos: repos,
          advised: readings |> Enum.flat_map(&elem(&1, 0)) |> Enum.uniq_by(& &1.ghsa),
          not_measured: registry_failures ++ Enum.flat_map(readings, &elem(&1, 1))
        }

      {:error, why} ->
        %{repos: repos, advised: [], not_measured: registry_failures ++ [why]}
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
          for adv <- global_list(url), not MapSet.member?(named, adv["ghsa_id"]) do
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

  defp listed(answer, name, pkg, version, osv_ids, where) do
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
  def affecting(adv, pkg, version, osv_ids, where) do
    case adv["vulnerabilities"] do
      [_ | _] = entries ->
        entries
        |> Enum.filter(&about?(&1, pkg))
        |> Enum.reduce_while([], fn v, acc ->
          range = v["vulnerable_version_range"]

          case is_binary(range) && covers?(range, version) do
            {:ok, true} ->
              {:cont, [finding(adv, v, range, osv_ids, where) | acc]}

            {:ok, false} ->
              {:cont, acc}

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

  defp about?(entry, pkg) when is_map(entry) do
    package = if is_map(entry["package"]), do: entry["package"], else: %{}
    ecosystem = package["ecosystem"] |> text() |> String.downcase()
    name = package["name"] |> text() |> String.downcase() |> String.split("/") |> List.last()

    cond do
      ecosystem in ["erlang", "hex"] -> String.replace(name, "-", "_") == pkg
      ecosystem in @other_registries -> false
      true -> true
    end
  end

  defp about?(_entry, _pkg), do: true

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp finding(adv, v, range, osv_ids, where) do
    ghsa = adv["ghsa_id"]
    package = if is_map(v["package"]), do: v["package"], else: %{}

    %{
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
      {:ok, {{_, 200, _}, _h, resp}} ->
        vulns = Map.get(:json.decode(resp), "vulns", [])
        {:ok, MapSet.new(Enum.flat_map(vulns, &[&1["id"] | &1["aliases"] || []]))}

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
    case Process.get({:answer, url}) do
      nil ->
        answer =
          case http_get(url, headers) do
            {:ok, 200, body} -> decode(body, url)
            {:ok, status, _} -> {:error, "#{url} answered #{status}"}
            {:error, why} -> {:error, why}
          end

        Process.put({:answer, url}, answer)
        answer

      answer ->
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

code =
  case System.argv() do
    ["--self-test"] ->
      AdvisoryWatch.self_test()

    [] ->
      AdvisoryWatch.run("mix.lock")

    [path] ->
      AdvisoryWatch.run(path)

    _ ->
      IO.puts("usage: elixir tools/advisory_watch.exs [--self-test | <mix.lock>]")
      2
  end

System.halt(code)
