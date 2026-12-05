# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.KeptTermsTest do
  # tools/kept_terms.sh and tools/text_terms.sh read terms kept outside the tree: from
  # PUBLICATION_TERMS, or the file `git config publication.termsFile` names. These run both
  # scripts against a repository made here, with terms made up here, and with the machine's
  # own git configuration and any PUBLICATION_TERMS of the run shut out.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @kept Path.expand("tools/kept_terms.sh")
  @text Path.expand("tools/text_terms.sh")

  defp env(extra) do
    [
      {"PUBLICATION_TERMS", nil},
      {"PUBLICATION_TERMS_REQUIRED", nil},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_NOSYSTEM", "1"}
    ] ++ extra
  end

  defp repo(dir) do
    r = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(r, "docs"))
    {_, 0} = System.cmd("git", ["init", "-q", r], env: env([]))
    File.write!(Path.join(r, "a.txt"), "nothing to see\n")
    File.write!(Path.join([r, "docs", "b.md"]), "line one\nan Elephant stands here\n")
    {_, 0} = System.cmd("git", ["-C", r, "add", "a.txt", "docs/b.md"], env: env([]))
    # On disk and not tracked: not in any commit, so not read.
    File.write!(Path.join(r, "untracked.txt"), "elephant\n")
    r
  end

  defp kept(r, extra),
    do: System.cmd("bash", [@kept], cd: r, env: env(extra), stderr_to_stdout: true)

  defp text(r, input, extra) do
    file = Path.join(r, "../input.txt")
    File.write!(file, input)

    System.cmd("bash", ["-c", ~S(bash "$1" < "$2"), "_", @text, file],
      cd: r,
      env: env(extra),
      stderr_to_stdout: true
    )
  end

  test "a tracked line that carries a kept term is printed as path:line:text, and the exit is 1",
       %{tmp_dir: dir} do
    r = repo(dir)

    assert kept(r, [{"PUBLICATION_TERMS", "zebra\nelephant"}]) ==
             {"docs/b.md:2:an Elephant stands here\n", 1}
  end

  test "blank lines among the terms match nothing", %{tmp_dir: dir} do
    r = repo(dir)
    assert kept(r, [{"PUBLICATION_TERMS", "\n  \nzebra\n\n"}]) == {"", 0}
  end

  test "with no terms nothing is checked: exit 3, or 2 where they are required", %{tmp_dir: dir} do
    r = repo(dir)
    assert kept(r, []) == {"", 3}
    assert kept(r, [{"PUBLICATION_TERMS", " \n"}]) == {"", 3}
    assert {out, 2} = kept(r, [{"PUBLICATION_TERMS_REQUIRED", "1"}])
    assert out =~ "no terms supplied"
  end

  test "with the variable empty, the file git config publication.termsFile names is read", %{
    tmp_dir: dir
  } do
    r = repo(dir)
    terms = Path.join(dir, "terms.txt")
    File.write!(terms, "elephant\n")
    {_, 0} = System.cmd("git", ["-C", r, "config", "publication.termsFile", terms], env: env([]))
    assert kept(r, []) == {"docs/b.md:2:an Elephant stands here\n", 1}
    # The variable, where set, is what is read.
    assert kept(r, [{"PUBLICATION_TERMS", "zebra"}]) == {"", 0}
  end

  test "text_terms.sh holds its input to the kept terms as well as its own", %{tmp_dir: dir} do
    r = repo(dir)
    input = "a title\nSigned-off-by: someone\nwe met an elephant\n"
    assert text(r, input, []) == {"", 0}
    assert text(r, input, [{"PUBLICATION_TERMS", "\nELEPHANT\n"}]) == {"we met an elephant\n", 1}
    assert text(r, "Co-Authored-By: x\n", []) == {"Co-Authored-By: x\n", 1}
    assert {out, 2} = text(r, input, [{"PUBLICATION_TERMS_REQUIRED", "1"}])
    assert out =~ "no kept terms supplied"
  end
end
