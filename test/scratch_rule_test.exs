# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ScratchRuleTest do
  # The scratch-directory rule, held (G-210). The shared temporary directory is writable by every
  # account on the machine, so a directory there under a name another account can guess, made by
  # a call that accepts one already there, is theirs to fill before the suite or a tool uses it;
  # and a tool that runs mix from a directory under it with no .tool-versions of its own runs
  # the Elixir a .tool-versions further up names. The rule, and the shapes this test refuses:
  #
  #   tests   take a scratch directory from BeamMCP.TestTmp.dir!/1 (test_helper.exs) or ExUnit's
  #           `@tag :tmp_dir` (under the checkout); `System.tmp_dir` and "/tmp" appear nowhere
  #           else under test/
  #   tools   make one with mktemp; `mkdir -p` of a path under TMPDIR or /tmp is refused; a
  #           script that cds into a mktemp directory and runs mix or elixir writes a
  #           .tool-versions there first; in a script without `set -e`, a failed mktemp stops it
  #   and     a script that makes a repository clears git's local variables first (an inherited
  #           GIT_DIR sends its commits elsewhere), and `cd "$(...)"` is only `cd "$(dirname ...)"`:
  #           `cd ""` succeeds and stays put, so any other answer is checked before the cd
  #
  # Each rule is checked on the tree and on a planted case it must refuse.
  use ExUnit.Case, async: true

  @self "test/scratch_rule_test.exs"

  defp tests do
    for path <- Path.wildcard("test/**/*.{ex,exs}"),
        path not in ["test/test_helper.exs", @self],
        do: {path, File.read!(path)}
  end

  defp scripts do
    for path <- Path.wildcard("tools/**/*"),
        File.regular?(path),
        text = File.read!(path),
        String.ends_with?(path, ".sh") or
          text =~ ~r/\A#!\S*\b(ba)?sh\b|\A#!\/usr\/bin\/env (ba)?sh\b/,
        do: {path, text}
  end

  defp code_lines(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _} -> line =~ ~r/^\s*#/ end)
  end

  defp at(path, n, line), do: "#{path}:#{n}: #{String.trim(line)}"

  def test_violations({path, text}) do
    for {line, n} <- code_lines(text),
        line =~ ~r/System\.tmp_dir|["']\/tmp\b/,
        do: at(path, n, line)
  end

  def mkdir_violations({path, text}) do
    for {line, n} <- code_lines(text),
        line =~ ~r/\bmkdir\s+-\w*p\w*(.*)(\$\{?TMPDIR\b|["'\s]\/tmp\b)/,
        do: at(path, n, line)
  end

  def tool_versions_violations({path, text}) do
    lines = code_lines(text)

    vars =
      for {line, _} <- lines,
          [_, var] <- [Regex.run(~r/\b(\w+)=\$\(mktemp\s+-d\b/, line)],
          do: var

    runs_mix? = Enum.any?(lines, fn {line, _} -> line =~ ~r/(^|[\s;(&|])(mix|elixir)\s/ end)

    for var <- vars,
        runs_mix?,
        {line, n} <- lines,
        line =~ ~r/\bcd\s+"?\$\{?#{var}\b/,
        not Enum.any?(lines, fn {l, m} ->
          m < n and l =~ ~r/\$\{?#{var}\b[^"\s]*\/\.tool-versions/
        end),
        do: at(path, n, line)
  end

  def mktemp_violations({path, text}) do
    if text =~ ~r/^\s*set\s+-\w*e/m do
      []
    else
      for {line, n} <- code_lines(text),
          line =~ ~r/\$\(mktemp\b/,
          not (line =~ ~r/\|\||^\s*if\s+!/),
          do: at(path, n, line)
    end
  end

  def git_init_violations({path, text}) do
    if text =~ ~r/^[^#\n]*\bgit\s+init\b/m and not (text =~ "git rev-parse --local-env-vars"),
      do: ["#{path}: makes a repository and does not clear git's local variables"],
      else: []
  end

  def cd_violations({path, text}) do
    for {line, n} <- code_lines(text),
        line =~ ~r/\bcd\s+"\$\((?!dirname\s)/,
        do: at(path, n, line)
  end

  test "no test makes a scratch directory in the shared temporary directory but through the helper" do
    assert Enum.flat_map(tests(), &test_violations/1) == []
    assert test_violations({"t.exs", ~s|dir = Path.join(System.tmp_dir!(), "x")|}) != []
    assert test_violations({"t.exs", ~s|File.mkdir_p!("/tmp/x")|}) != []
  end

  test "the helper makes an owner-only directory under a name no one can guess, and fails on one already there" do
    a = BeamMCP.TestTmp.dir!("scratch-rule")
    b = BeamMCP.TestTmp.dir!("scratch-rule")
    on_exit(fn -> Enum.each([a, b], &File.rm_rf!/1) end)

    assert a != b
    assert Path.dirname(a) == System.tmp_dir!()
    assert Path.basename(a) =~ ~r/\Ascratch-rule-[a-z2-7]{26}\z/
    assert %File.Stat{type: :directory, mode: mode} = File.lstat!(a)
    assert Bitwise.band(mode, 0o777) == 0o700
    assert {:error, :eexist} = File.mkdir(a)
    assert_raise ArgumentError, fn -> BeamMCP.TestTmp.dir!("../x") end
  end

  test "no tool makes a directory under the shared temporary directory with mkdir -p" do
    assert Enum.flat_map(scripts(), &mkdir_violations/1) == []
    assert mkdir_violations({"t.sh", ~s|mkdir -p "${TMPDIR:-/tmp}/x"|}) != []
    assert mkdir_violations({"t.sh", ~s|mkdir -p /tmp/x|}) != []
    assert mkdir_violations({"t.sh", ~s|mkdir -p "$work/tmp/x"|}) == []
  end

  test "a tool that runs mix from a mktemp directory writes its .tool-versions there first" do
    assert Enum.flat_map(scripts(), &tool_versions_violations/1) == []

    bad = ~s|work=$(mktemp -d)\ncd "$work"\nmix deps.get\n|

    good =
      ~s|work=$(mktemp -d)\ncp .tool-versions "$work/.tool-versions"\ncd "$work"\nmix deps.get\n|

    sub = ~s|work=$(mktemp -d)\n(cd "$work/src" && mix deps.get)\n|
    assert tool_versions_violations({"t.sh", bad}) != []
    assert tool_versions_violations({"t.sh", good}) == []
    assert tool_versions_violations({"t.sh", sub}) != []
  end

  test "a failed mktemp stops a script that runs without set -e" do
    assert Enum.flat_map(scripts(), &mktemp_violations/1) == []
    assert mktemp_violations({"t.sh", ~s|work=$(mktemp -d)\ncd "$work"\n|}) != []
    assert mktemp_violations({"t.sh", ~s|work=$(mktemp -d) \|\| exit 2\n|}) == []
    assert mktemp_violations({"t.sh", ~s|set -euo pipefail\nwork=$(mktemp -d)\n|}) == []
  end

  test "a tool that makes a repository clears git's local variables, and no cd follows an unchecked answer" do
    assert Enum.flat_map(scripts(), &git_init_violations/1) == []
    assert Enum.flat_map(scripts(), &cd_violations/1) == []
    assert git_init_violations({"t.sh", "git init -q .\n"}) != []

    assert git_init_violations(
             {"t.sh", "unset $(git rev-parse --local-env-vars)\ngit init -q .\n"}
           ) == []

    assert cd_violations({"t.sh", ~s|cd "$(git rev-parse --show-toplevel)" \|\| exit 1|}) != []
    assert cd_violations({"t.sh", ~s|here=$(cd "$(dirname "$0")" && pwd)|}) == []
  end
end
