# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# The advisories the dependency audit cannot see yet.
#
#     elixir tools/advisory_watch.exs              read mix.lock, the registry and each source
#                                                  repository; print one line per finding
#     elixir tools/advisory_watch.exs --self-test  the range reader against fixed cases, offline
#
# WHY. `mix hex.audit` (tools/audit.sh) reads OSV, and OSV imports a package repository's
# GitHub advisory some time after the repository publishes it. On 2026-11-29 Bandit's
# GHSA-j9wq-h5xx-5qx5 (published by its repository 2026-11-16, `<= 1.14.1`, fixed 1.15.0) was
# a 404 from api.osv.dev and from GitHub's global advisory database, and an OSV query for
# bandit 1.14.1 listed nothing: the audit would have passed a lock on a version it covers. So
# this reads the source of the advisory itself: for every hex package in the lock, its GitHub
# repository from the registry's `links`, and that repository's published security advisories
# from GitHub's API, and it holds the locked version to each advisory's vulnerable range.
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
# lock. Needs Erlang/OTP 27 or later (`:json`) and network access; no Mix project, no deps.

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

  def self_test do
    bad =
      Enum.reject(@cases, fn {range, v, want} -> covers?(range, v) == {:ok, want} end) ++
        Enum.reject(@unreadable, &match?({:error, _}, requirement(&1)))

    if bad == [] do
      IO.puts(
        "advisory-watch self-test ok: #{length(@cases)} ranges held, #{length(@unreadable)} unreadable refused"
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

    for {pkg, v, {:unwatched, why}} <- results, do: IO.puts("unwatched: #{pkg} #{v} (#{why})")
    failures = for {pkg, v, {:not_measured, why}} <- results, do: {pkg, v, why}
    findings = for {pkg, v, {:advised, list}} <- results, f <- list, do: {pkg, v, f}

    for {pkg, v, why} <- failures, do: IO.puts("NOT MEASURED: #{pkg} #{v}: #{why}")

    for {pkg, v, f} <- findings do
      IO.puts(
        "advised: #{pkg} #{v} is in #{f.ghsa} (#{f.severity}, range \"#{f.range}\", " <>
          "patched #{f.patched || "none"}, #{f.osv}): #{f.summary} #{f.url}"
      )
    end

    watched =
      Enum.count(results, fn {_, _, r} -> match?({:clean, _}, r) or match?({:advised, _}, r) end)

    cond do
      failures != [] ->
        IO.puts(
          "advisory-watch NOT MEASURED: #{length(failures)} of #{map_size(hex)} packages could not be read"
        )

        2

      findings != [] ->
        IO.puts("advisory-watch FAIL: #{length(findings)} advisory finding(s) against the lock")
        1

      true ->
        IO.puts(
          "advisory-watch ok: #{map_size(hex)} locked hex packages, #{watched} watched at their " <>
            "repositories, no published advisory covers a locked version"
        )

        0
    end
  end

  defp watch(pkg, version) do
    with {:ok, meta} <- get_json("https://hex.pm/api/packages/#{pkg}"),
         {:ok, repo} <- github_repo(meta),
         {:ok, advisories} <- advisories(repo),
         {:ok, osv_ids} <- osv_ids(pkg, version) do
      Enum.reduce_while(advisories, {:clean, repo}, fn adv, acc ->
        case affecting(adv, pkg, version, osv_ids) do
          {:error, why} -> {:halt, {:not_measured, why}}
          [] -> {:cont, acc}
          hits -> {:cont, add(acc, hits)}
        end
      end)
    else
      {:unwatched, why} -> {:unwatched, why}
      {:error, why} -> {:not_measured, inspect(why)}
    end
  end

  defp add({:clean, _}, hits), do: {:advised, hits}
  defp add({:advised, list}, hits), do: {:advised, list ++ hits}

  defp github_repo(%{"meta" => %{"links" => links}}) when is_map(links) do
    links
    |> Map.values()
    |> Enum.find_value(fn url ->
      case Regex.run(~r{^https?://(?:www\.)?github\.com/([^/\s]+)/([^/\s#?]+)}i, to_string(url)) do
        [_, owner, repo] -> "#{owner}/#{String.replace_suffix(repo, ".git", "")}"
        _ -> nil
      end
    end)
    |> case do
      nil -> {:unwatched, "its registry links name no GitHub repository"}
      repo -> {:ok, repo}
    end
  end

  defp github_repo(_), do: {:unwatched, "its registry entry has no links"}

  # Published advisories only (a draft is not public); up to 100 per repository, which every
  # repository in this lock is far under -- more is said, not truncated silently.
  defp advisories(repo) do
    url = "https://api.github.com/repos/#{repo}/security-advisories?state=published&per_page=100"

    case get_json(url, github_headers()) do
      {:ok, list} when is_list(list) and length(list) < 100 ->
        {:ok, list}

      {:ok, list} when is_list(list) ->
        {:error, "#{repo}: 100 or more advisories, paging not read"}

      {:ok, other} ->
        {:error, "#{repo}: unexpected answer #{inspect(other) |> String.slice(0, 120)}"}

      {:error, why} ->
        {:error, "#{repo}: #{inspect(why)}"}
    end
  end

  defp affecting(adv, pkg, version, osv_ids) do
    vulns =
      for v <- adv["vulnerabilities"] || [],
          p = v["package"] || %{},
          p["ecosystem"] in ["erlang", "hex", nil],
          p["name"] in [pkg, nil, ""],
          do: v

    Enum.reduce_while(vulns, [], fn v, acc ->
      range = v["vulnerable_version_range"] || ""

      case covers?(range, version) do
        {:ok, true} -> {:cont, [finding(adv, v, range, osv_ids) | acc]}
        {:ok, false} -> {:cont, acc}
        {:error, why} -> {:halt, {:error, "#{adv["ghsa_id"]}: #{inspect(why)}"}}
      end
    end)
  end

  defp finding(adv, v, range, osv_ids) do
    ghsa = adv["ghsa_id"]

    %{
      ghsa: ghsa,
      severity: adv["severity"] || "unrated",
      range: range,
      patched: v["patched_versions"],
      summary: adv["summary"] || "",
      url: adv["html_url"] || "",
      osv:
        if(MapSet.member?(osv_ids, ghsa),
          do: "in OSV, so the audit sees it too",
          else: "NOT in OSV for this version yet: the audit cannot see it"
        )
    }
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
        {:error, "OSV query for #{pkg} #{version}: #{inspect(other) |> String.slice(0, 120)}"}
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

  defp get_json(url, headers \\ []) do
    case http_get(url, headers) do
      {:ok, 200, body} -> {:ok, :json.decode(body)}
      {:ok, status, _} -> {:error, "#{url} answered #{status}"}
      {:error, why} -> {:error, why}
    end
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
