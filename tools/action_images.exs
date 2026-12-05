# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0
#
# What each pinned action runs: every `uses:` in .github/workflows is held to a commit or a
# digest, and every action's own definition, read at that commit, is held to the same.
#
#     elixir tools/action_images.exs [<dir>]      read each action's action.yml at its pinned
#                                                 commit (in .github/workflows, or <dir>); print
#                                                 one line per action
#     elixir tools/action_images.exs --self-test  the reader against fixed definitions, offline
#
# WHY. A `uses: owner/repo@<commit>` fixes the action's files, not what they run. An action of
# `runs.using: docker` names its container in action.yml, and a name by tag
# (`docker://registry/image:v1`) is whatever the registry serves for that tag on the day: the
# job can change without a change in this repository or in the pinned commit. A composite
# action's steps are `uses:` lines of their own, pinned or not by the action's author. So the
# definition is read at the pinned commit, and followed into a composite action's steps.
#
# WHAT PASSES. An action that runs on node; a container named by digest (`@sha256:`) or built
# from a Dockerfile in the pinned commit; a composite action whose every step does. A step
# that runs a container directly (`uses: docker://...`) must name it by digest.
#
# THE ONE EXCEPTION, BY NAME. ossf/scorecard-action names its image by tag (upstream issue
# ossf/scorecard-action#1676). Running the image by digest instead is not open to this
# repository: the Scorecard results API accepts a published result only from a workflow whose
# Scorecard step is the action or its image by tag (its verifier reads `docker://image@digest`
# as an unknown step). The exception holds that action at that commit with that image, so a
# new version of the action is read again, not passed.
#
# Exit 0: every action passes. 1: one does not. 2: a definition could not be read (NOT
# MEASURED).

defmodule ActionImages do
  @ua ~c"beam_mcp-action-images (+https://github.com/ScriptKittyOS/beam_mcp)"

  @excepted %{
    {"ossf/scorecard-action", "23f22cd43608bae7a1f1fa2603d7314dee9538a5"} =>
      "docker://ghcr.io/ossf/scorecard-action:v2.6.0"
  }

  @commit ~r/\A[0-9a-f]{40}\z/

  # ---- reading a definition -----------------------------------------------------------------

  # The `runs:` block of an action.yml: its `using:`, its `image:`, and its steps' `uses:`.
  # The keys this reads are scalars at fixed places; nothing else in the file is used.
  def runs(text) do
    lines = String.split(text, ~r/\r?\n/)

    block =
      lines
      |> Enum.drop_while(&(not Regex.match?(~r/\Aruns:\s*(#.*)?\z/, &1)))
      |> Enum.drop(1)
      |> Enum.take_while(&(&1 == "" or Regex.match?(~r/\A(\s|#)/, &1)))

    %{
      using: scalar(block, "using"),
      image: scalar(block, "image"),
      uses:
        for(
          line <- block,
          [_, v] <- [Regex.run(~r/\A\s*(?:-\s+)?uses:\s*(.+)\z/, line)],
          do: unquote_value(v)
        )
    }
  end

  defp scalar(block, key) do
    Enum.find_value(block, fn line ->
      case Regex.run(~r/\A\s{1,4}#{key}:\s*(.+)\z/, line) do
        [_, v] -> unquote_value(v)
        nil -> nil
      end
    end)
  end

  defp unquote_value(v) do
    v = v |> String.replace(~r/\s+#.*\z/, "") |> String.trim()

    case Regex.run(~r/\A(["'])(.*)\1\z/, v) do
      [_, _, inner] -> inner
      nil -> v
    end
  end

  # ---- judging ------------------------------------------------------------------------------

  # `uses:` of a workflow or of a composite step: {:action, repo, path, ref}, {:docker, image},
  # or {:local, path}.
  def parse_uses("docker://" <> _ = image), do: {:docker, image}
  def parse_uses("./" <> _ = path), do: {:local, path}

  def parse_uses(uses) do
    case String.split(uses, "@", parts: 2) do
      [name, ref] ->
        case String.split(name, "/", parts: 3) do
          [owner, repo] -> {:action, "#{owner}/#{repo}", "", ref}
          [owner, repo, path] -> {:action, "#{owner}/#{repo}", path <> "/", ref}
          _ -> {:unreadable, uses}
        end

      _ ->
        {:unreadable, uses}
    end
  end

  def digest?(image), do: Regex.match?(~r/@sha256:[0-9a-f]{64}\z/, image)

  # One verdict for a definition already read: :ok, {:finding, why}, or {:follow, [uses]}.
  def judge(repo, ref, %{using: using, image: image, uses: uses}) do
    cond do
      is_binary(using) and Regex.match?(~r/\Anode[0-9]+\z/, using) ->
        :ok

      using == "docker" and is_binary(image) and String.starts_with?(image, "docker://") ->
        cond do
          digest?(image) -> :ok
          Map.get(@excepted, {repo, ref}) == image -> {:excepted, image}
          true -> {:finding, "runs a container named by tag: #{image}"}
        end

      using == "docker" and is_binary(image) ->
        # A Dockerfile in the pinned commit: built from files the commit fixes.
        :ok

      using == "composite" ->
        {:follow, uses}

      true ->
        {:finding, "a definition this reader does not know (using: #{inspect(using)})"}
    end
  end

  # Every `uses:` the workflows hold, with the file it is in.
  def workflow_uses(dir) do
    for file <- Path.wildcard(Path.join(dir, "*.{yml,yaml}")) |> Enum.sort(),
        line <- File.read!(file) |> String.split(~r/\r?\n/),
        [_, v] <- [Regex.run(~r/\A\s*(?:-\s+)?uses:\s*(.+)\z/, line)],
        uniq: true,
        do: {Path.basename(file), unquote_value(v)}
  end

  # Checks one `uses:`; `fetch` reads a definition. Returns a list of {:ok | :excepted |
  # :finding | :not_measured, who, text}.
  def check(uses, fetch, depth \\ 0, seen \\ MapSet.new())

  def check(uses, _fetch, depth, _seen) when depth > 4,
    do: [{:not_measured, uses, "composite actions nested deeper than four"}]

  def check(uses, fetch, depth, seen) do
    case parse_uses(uses) do
      {:docker, image} ->
        if digest?(image),
          do: [{:ok, uses, "a container by digest"}],
          else: [{:finding, uses, "runs a container named by tag"}]

      {:local, path} ->
        [{:finding, uses, "a local action (#{path}); this reader follows pinned actions only"}]

      {:unreadable, _} ->
        [{:finding, uses, "a `uses:` this reader cannot read"}]

      {:action, repo, path, ref} ->
        cond do
          not Regex.match?(@commit, ref) ->
            [{:finding, uses, "not pinned by a commit"}]

          MapSet.member?(seen, uses) ->
            []

          true ->
            read(uses, repo, path, ref, fetch, depth, MapSet.put(seen, uses))
        end
    end
  end

  defp read(uses, repo, path, ref, fetch, depth, seen) do
    case fetch.(repo, path, ref) do
      {:ok, text} ->
        case judge(repo, ref, runs(text)) do
          :ok ->
            [{:ok, uses, runs(text).using}]

          {:excepted, image} ->
            [{:excepted, uses, "runs #{image}, named by tag (the named exception)"}]

          {:finding, why} ->
            [{:finding, uses, why}]

          {:follow, []} ->
            [{:ok, uses, "composite, no step calls an action"}]

          {:follow, steps} ->
            inner = Enum.flat_map(steps, &check(&1, fetch, depth + 1, seen))
            [{:ok, uses, "composite, #{length(steps)} step(s) followed"} | inner]
        end

      {:error, why} ->
        [{:not_measured, uses, why}]
    end
  end

  # ---- the run ------------------------------------------------------------------------------

  def run(dir) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])
    all = workflow_uses(dir)
    distinct = all |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    fetch = &fetch_definition/3
    results = Enum.flat_map(distinct, &check(&1, fetch))

    for {kind, who, text} <- results, do: IO.puts("  #{label(kind)} #{who}: #{text}")

    # An exception no workflow uses any more is a stale line, read as a finding.
    used = for {:excepted, who, _} <- results, do: who

    stale =
      for {{repo, ref}, _image} <- @excepted, "#{repo}@#{ref}" not in used, do: "#{repo}@#{ref}"

    for s <- stale, do: IO.puts("  FINDING   #{s}: an exception no workflow reaches; remove it")
    summarize(results, stale, length(distinct))
  end

  defp label(:ok), do: "ok       "
  defp label(:excepted), do: "excepted "
  defp label(:finding), do: "FINDING  "
  defp label(:not_measured), do: "NOT READ "

  defp summarize(results, stale, n) do
    count = fn k -> Enum.count(results, &(elem(&1, 0) == k)) end

    cond do
      count.(:not_measured) > 0 ->
        IO.puts("action-images NOT MEASURED: #{count.(:not_measured)} definition(s) not read")
        2

      count.(:finding) + length(stale) > 0 ->
        IO.puts("action-images FAIL: #{count.(:finding) + length(stale)} finding(s)")
        1

      true ->
        IO.puts(
          "action-images ok: #{n} pinned uses, #{length(results)} definitions read, " <>
            "#{count.(:excepted)} by the named exception"
        )

        0
    end
  end

  defp fetch_definition(repo, path, ref) do
    Enum.reduce_while(["action.yml", "action.yaml"], {:error, "no action.yml"}, fn name, acc ->
      url = "https://raw.githubusercontent.com/#{repo}/#{ref}/#{path}#{name}"

      case http_get(url) do
        {:ok, 200, body} -> {:halt, {:ok, body}}
        {:ok, 404, _} -> {:cont, acc}
        {:ok, status, _} -> {:halt, {:error, "#{url} answered #{status}"}}
        {:error, why} -> {:halt, {:error, "#{url}: #{inspect(why)}"}}
      end
    end)
  end

  defp http_get(url) do
    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    req = {String.to_charlist(url), [{~c"user-agent", @ua}]}

    case :httpc.request(:get, req, [ssl: ssl, timeout: 30_000], body_format: :binary) do
      {:ok, {{_, status, _}, _h, body}} -> {:ok, status, body}
      {:error, why} -> {:error, why}
    end
  end

  # ---- the self-test ------------------------------------------------------------------------

  @c40 String.duplicate("a", 40)
  @d64 String.duplicate("0", 64)

  @defs %{
    "o/node" => "name: n\nruns:\n  using: 'node24'\n  main: 'dist/index.js'\n",
    "o/tagged" => "runs:\n  using: \"docker\"\n  image: \"docker://ghcr.io/o/x:v1\"\n",
    "o/digest" => "runs:\n  using: docker\n  image: docker://ghcr.io/o/x@sha256:#{@d64}\n",
    "o/dockerfile" => "runs:\n  using: docker\n  image: Dockerfile\n",
    "o/composite-good" =>
      "runs:\n  using: \"composite\"\n  steps:\n    - uses: o/node@#{@c40} # v1\n      with:\n        a: b\n",
    "o/composite-bad" =>
      "runs:\n  using: composite\n  steps:\n    - name: x\n      uses: o/node@v4\n    - uses: o/tagged@#{@c40}\n",
    "o/unknown" => "runs:\n  using: 'node12-ish'\n",
    "o/sub" => "runs:\n  using: node24\n  main: x.js\n"
  }

  def self_test do
    fetch = fn repo, _path, _ref ->
      case Map.fetch(@defs, repo) do
        {:ok, text} -> {:ok, text}
        :error -> {:error, "planted: no such action"}
      end
    end

    kinds = fn uses -> check(uses, fetch) |> Enum.map(&elem(&1, 0)) end

    cases = [
      {"o/node@#{@c40}", [:ok]},
      {"o/node@v4", [:finding]},
      {"o/node@#{String.duplicate("a", 39)}", [:finding]},
      {"o/tagged@#{@c40}", [:finding]},
      {"o/digest@#{@c40}", [:ok]},
      {"o/dockerfile@#{@c40}", [:ok]},
      {"o/composite-good@#{@c40}", [:ok, :ok]},
      {"o/composite-bad@#{@c40}", [:ok, :finding, :finding]},
      {"o/unknown@#{@c40}", [:finding]},
      {"o/sub/path@#{@c40}", [:ok]},
      {"o/missing@#{@c40}", [:not_measured]},
      {"docker://ghcr.io/o/x:v1", [:finding]},
      {"docker://ghcr.io/o/x@sha256:#{@d64}", [:ok]},
      {"./local", [:finding]}
    ]

    bad = for {uses, want} <- cases, (got = kinds.(uses)) != want, do: {uses, want, got}

    # The exception holds the exact action, commit and image; a moved commit or image is not
    # excepted.
    scorecard =
      "runs:\n  using: \"docker\"\n  image: \"docker://ghcr.io/ossf/scorecard-action:v2.6.0\"\n"

    moved = String.replace(scorecard, "v2.6.0", "v2.7.0")
    sc = "ossf/scorecard-action"
    pinned = "23f22cd43608bae7a1f1fa2603d7314dee9538a5"

    exc = [
      {judge(sc, pinned, runs(scorecard)),
       {:excepted, "docker://ghcr.io/ossf/scorecard-action:v2.6.0"}},
      {elem(judge(sc, pinned, runs(moved)), 0), :finding},
      {elem(judge(sc, @c40, runs(scorecard)), 0), :finding}
    ]

    bad = bad ++ for {got, want} <- exc, got != want, do: {:exception, want, got}

    # The workflow reader: list items, quotes and trailing comments.
    dir = Path.join(System.tmp_dir!(), "action-images-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "a.yml"), """
    jobs:
      j:
        steps:
          - uses: o/node@#{@c40} # v1
          - name: x
            uses: "o/digest@#{@c40}"
          - run: echo uses: not/this@v1
    """)

    read = workflow_uses(dir) |> Enum.map(&elem(&1, 1))
    File.rm_rf!(dir)
    want = ["o/node@#{@c40}", "o/digest@#{@c40}"]
    bad = if read == want, do: bad, else: bad ++ [{:workflow_uses, want, read}]

    if bad == [] do
      IO.puts("action-images self-test ok: #{length(cases) + length(exc) + 1} cases")
      0
    else
      IO.puts("action-images self-test FAIL: #{inspect(bad)}")
      1
    end
  end
end

code =
  case System.argv() do
    ["--self-test"] ->
      ActionImages.self_test()

    args when length(args) <= 1 ->
      try do
        ActionImages.run(List.first(args, ".github/workflows"))
      rescue
        e ->
          IO.puts("action-images NOT MEASURED: the reader raised #{inspect(e.__struct__)}")
          2
      end

    _ ->
      IO.puts("usage: elixir tools/action_images.exs [--self-test | <workflows directory>]")
      2
  end

System.halt(code)
