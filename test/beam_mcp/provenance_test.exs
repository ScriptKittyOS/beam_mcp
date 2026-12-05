# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.ProvenanceTest do
  @moduledoc """
  The README's provenance claim, pinned in its parts. (1) The workflow that attests the release
  tarball exists, runs on release tags, builds with the canonical script, pins the attestation
  action by commit, scopes the attestation permissions to its job, and verifies against the
  bytes hex.pm serves -- by source, because the run happens on GitHub. (2) The tarball
  `tools/release_tarball.sh` builds is canonical BY STRUCTURE, not by luck: every entry mode
  644, the entry order the sorted expansion of `files:`, the tarball's sha256 the checksum hex
  prints -- so the same commit gives the same bytes on any machine. A review lane measured the
  two ways a working-tree build is not: on-disk modes (umask) and readdir order (filesystem).
  Building twice on one machine proved nothing about that, which is why this test does not.
  """
  use ExUnit.Case, async: false

  @workflow ".github/workflows/provenance.yml"
  @page "docs/provenance.md"
  @package "beam_mcp"
  # The blocks that check an attestation at the tag's commit: build provenance, the SBOM,
  # the signature.
  @kinds [:plain, :sbom, :signature]

  test "the provenance workflow attests the canonical tarball on a release tag, pinned by commit, and verifies against hex.pm" do
    wf = File.read!(@workflow)
    assert wf =~ ~r/^\s+tags: \["v\*"\]/m
    assert wf =~ ~r/^\s+workflow_dispatch:/m
    assert wf =~ "tools/release_tarball.sh"
    assert wf =~ ~r/uses: actions\/attest-build-provenance@[0-9a-f]{40} # v[0-9.]+$/m
    assert wf =~ ~r/subject-path: beam_mcp-/
    assert wf =~ "https://repo.hex.pm/tarballs/beam_mcp-"
    assert wf =~ "gh attestation verify"

    # On a run that claims a release (a tag's own run, or a manual run given a release tag as
    # `ref`) a digest mismatch fails the run; on a branch head the tarball is nobody's release and
    # the same mismatch is NOT MEASURED -- a manual run must be able to be green, or it proves
    # nothing (a review lane found the proof run red by construction). Pinned by BEHAVIOUR: the
    # step's script is lifted from the file and run, with a curl that answers 200 and bytes
    # that do not match, claimed and not. A shape pin cannot enumerate shapes (two lanes'
    # plants passed one); running the step is the exact pin, and it costs a fake curl.
    # Four cases: a 200 with the wrong bytes, and a 404, each claimed and not. The fake curl
    # answers the code it is given; the fake gh is on the same PATH so no plant can reach the
    # real one (a lane found the real gh reached under a plant that skipped the mismatch).
    for {claimed, code, expected_exit, expected_line} <- [
          {"false", "200", 0, "NOT MEASURED: hex.pm serves"},
          {"true", "200", 1, "FAIL: the published tarball is not the bytes"},
          {"false", "404", 0, "NOT MEASURED: hex.pm answered 404"},
          {"true", "404", 1, "FAIL: hex.pm answered 404"}
        ] do
      {out, exit} = run_hex_step(wf, claimed, code)

      assert exit == expected_exit,
             "CLAIMED=#{claimed} code=#{code}: exit #{exit}, output:\n#{out}"

      assert out =~ expected_line
      # On a 200 the fake's bytes were read and hashed: the step compared real digests.
      if code == "200",
        do:
          assert(
            out =~
              "published sha256 2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
          )

      refute out =~ "fake gh reached"
    end

    # The attestation permissions are the attesting job's, not the workflow's: the top-level
    # block grants read only, and id-token/attestations appear inside a job's block.
    [top | _] = String.split(wf, ~r/^jobs:/m)
    assert top =~ ~r/^permissions:\n  contents: read\n/m
    refute top =~ "id-token"
    assert wf =~ ~r/^    permissions:\n(      [a-z-]+: [a-z]+\n)*      id-token: write\n/m
    assert wf =~ ~r/^      attestations: write$/m

    # The workflow attests; the owner publishes. Its comment says so by name, so the check is
    # on the lines that run: none may invoke hex.publish.
    publishing =
      wf |> String.split("\n") |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))

    assert Enum.filter(publishing, &String.contains?(&1, "hex.publish")) == []
  end

  # The hex.pm step's `run:` block, run by bash with a fake curl on PATH that writes a file and
  # answers the code given -- so the bytes published (sha256 of "hello") never equal the built
  # digest given, and the mismatch branch is the one exercised. A fake gh is never reached on a
  # mismatch. The version and the built digest arrive as the step's `env:` gives them.
  defp run_hex_step(wf, claimed, code) do
    curl =
      "#!/bin/sh\nwhile [ $# -gt 0 ]; do case $1 in -o) printf hello > \"$2\"; shift;; esac; shift; done; printf #{code}\n"

    run_step(
      wf,
      "verify the attestation against the bytes hex.pm serves for this version",
      [
        {"CLAIMED", claimed},
        {"VERSION", "0.5.0"},
        {"BUILT_SHA256", "deadbeef"},
        {"GITHUB_REPOSITORY", "ScriptKittyOS/beam_mcp"},
        {"GH_TOKEN", "unused"}
      ],
      %{"curl" => curl, "gh" => "#!/bin/sh\necho \"fake gh reached: $*\"; exit 3\n"}
    )
  end

  # A named step's `run: |` block, lifted from the file and run by bash in a directory of its
  # own, with the given commands first on PATH.
  defp run_step(wf, name, env, fakes) do
    [_, rest] = String.split(wf, name, parts: 2)
    [_, rest] = String.split(rest, "run: |\n", parts: 2)
    [script | _] = String.split(rest, "\n      - ", parts: 2)

    dir = BeamMCP.TestTmp.dir!("beam_mcp-step")
    File.mkdir_p!(Path.join(dir, "bin"))

    for {command, text} <- fakes do
      path = Path.join([dir, "bin", command])
      File.write!(path, text)
      File.chmod!(path, 0o755)
    end

    File.write!(Path.join(dir, "step.sh"), script)

    try do
      System.cmd("bash", ["step.sh"],
        cd: dir,
        stderr_to_stdout: true,
        env: [
          {"PATH", Path.join(dir, "bin") <> ":" <> System.get_env("PATH")},
          {"GITHUB_ENV", Path.join(dir, "github.env")} | env
        ]
      )
    after
      File.rm_rf!(dir)
    end
  end

  # A manual run's `ref` is typed by a person. Until 1.0.2 the first step read
  # tools/hex-version from whatever it named, and gave what it read to `mix local.hex`, before
  # the build step held the ref to a release tag. Pinned by running the step: with a ref that
  # is not a release tag, neither git nor mix is reached.
  test "the ref a manual run is given is held to a release tag before git reads from it or mix runs" do
    wf = File.read!(@workflow)
    sha = String.duplicate("a", 40)

    # The fake git knows one tag, v1.0.1, and answers `show` with the text in HEX_VERSION.
    git = """
    #!/bin/sh
    echo "git $*" >> reached
    case "$1" in
      rev-parse) [ "$4" = "refs/tags/v1.0.1" ] ;;
      show) printf '%s\\n' "${HEX_VERSION}" ;;
    esac
    """

    mix = "#!/bin/sh\necho \"mix $*\" >> reached; echo \"fake mix reached: $*\"\n"

    step = fn ref, hex ->
      run_step(
        wf,
        "the pinned Hex (tools/hex-version of the tree being built)",
        [{"INPUT_REF", ref}, {"GITHUB_SHA", sha}, {"HEX_VERSION", hex}],
        %{"git" => git, "mix" => mix}
      )
    end

    for ref <- [
          "main",
          "--upload-pack=x",
          "v1.0.1;id",
          "v1.0.1 x",
          "refs/heads/main",
          "v1",
          "1.0.1"
        ] do
      {out, status} = step.(ref, "2.5.2")
      assert status == 1, "ref #{inspect(ref)}: exit #{status}\n#{out}"
      assert out =~ "ref must be a release tag"
      refute out =~ "fake mix reached", "ref #{inspect(ref)}: mix ran"
    end

    # A release tag's shape, and no such tag.
    {out, status} = step.("v9.9.9", "2.5.2")
    assert {status, out =~ "no tag v9.9.9", out =~ "fake mix reached"} == {1, true, false}

    # A tag that exists, and this run's own commit: mix is given the version read.
    for ref <- ["v1.0.1", ""] do
      {out, status} = step.(ref, "2.5.2")
      assert status == 0, "ref #{inspect(ref)}: exit #{status}\n#{out}"
      assert out =~ "fake mix reached: local.hex 2.5.2 --force"
    end

    # What the tree's tools/hex-version holds is held to a version before mix sees it.
    for hex <- ["2.5.2 --if-missing", "https://example.invalid/hex.ez", "", "2.5"] do
      {out, status} = step.("v1.0.1", hex)
      assert status == 1, "hex #{inspect(hex)}: exit #{status}\n#{out}"
      refute out =~ "fake mix reached", "hex #{inspect(hex)}: mix ran"
    end
  end

  # Three rules for every job of the workflow, read from the file. (1) A script is never
  # written by an expression: a `${{ ... }}` inside `run:` is pasted into the script before the
  # shell reads it, so a value with a quote in it becomes code; values arrive through `env:`.
  # The one expression left is a boolean GitHub computes, pinned by name. (2) No checkout
  # leaves the job's token in .git/config. (3) Every attestation check names the workflow
  # that must have attested, so an attestation made by another workflow of this repository
  # does not pass.
  test "no script is written by an expression, no checkout keeps the token, every attestation check names the workflow" do
    wf = File.read!(@workflow)

    in_scripts =
      for {script, _line} <- scripts(wf),
          [found] <- Regex.scan(~r/\$\{\{[^}]*\}\}/, script),
          do: found

    assert in_scripts == ["${{ github.ref_type == 'tag' }}"]

    checkouts = Regex.scan(~r/^ +- uses: actions\/checkout@[^\n]+\n((?: +[a-z#][^\n]*\n)*)/m, wf)
    assert length(checkouts) == 3

    for [_, with_block] <- checkouts,
        do: assert(with_block =~ ~r/^ +persist-credentials: false$/m, with_block)

    checks = Regex.scan(~r/^ +gh attestation verify (?:[^\n]*\\\n)*[^\n]*/m, wf)
    assert length(checks) == 4

    for [check] <- checks do
      assert check =~
               ~s(--signer-workflow "${GITHUB_REPOSITORY}/.github/workflows/provenance.yml"),
             check
    end

    # ...and to the git ref whose run made it. `--signer-workflow` names a file, at any ref:
    # 0.13.0's digest carries attestations this workflow made on two branches (measured
    # 2026-12-02), and each passed a check that named only the file.
    for [check] <- checks, do: assert(check =~ ~r/--source-ref "\$\{[A-Z_]+\}"/, check)

    # The page's commands name the tag, and the one release whose signature was attested on
    # a branch is said by name.
    page = File.read!(@page)

    commands =
      for [block] <- Regex.scan(~r/^```sh\n(?:(?!```)[^\n]*\n)*```$/m, page),
          [command] <-
            Regex.scan(
              ~r/^(?:[^\n]*\\\n)*[^\n]*gh attestation verify (?:[^\n]*\\\n)*[^\n]*/m,
              block
            ),
          do: command

    assert length(commands) >= 4

    for command <- commands,
        do: assert(command =~ ~s(--source-ref "refs/tags/v${v}"), command)

    assert page =~ "refs/heads/main"

    # A step that runs `elixir` inside `while read ... done < file` gives it something else
    # to read: on OTP 27 the VM took the rest of the list and one bundle of three was checked
    # (measured; OTP 28 and 29 did not).
    for [loop] <-
          Regex.scan(~r/while IFS= read -r bundle; do\n(?:[^\n]*\n)*? +done < [^\n]+/, wf),
        loop =~ "elixir " do
      assert loop =~ "< /dev/null", loop
    end

    # The tag check passes on GnuPG's word that the signature is good, not only on whose it
    # is: VALIDSIG is printed beside EXPKEYSIG and REVKEYSIG too (measured, GnuPG 2.4.4).
    assert page =~ "GOODSIG"

    # A ref is a name: every check this workflow makes of an attestation it made itself
    # holds the commit as well, and the page shows the reader how.
    own = Regex.scan(~r/gh attestation verify (?:[^\n]*\\\n)*[^\n]*/, wf) |> List.flatten()
    assert length(own) >= 5

    for command <- own,
        command =~ ~s(--source-ref "${GITHUB_REF}"),
        do: assert(command =~ ~s(--source-digest "${GITHUB_SHA}"), command)

    # The page's first command comes before the tag has been checked and names the ref
    # alone; every one after it is held to the commit the checked tag names, and takes that
    # commit from the tag check in the same command, so no block can be run with a commit
    # nothing checked or with none. A first cut of 1.0.2 held one command of the four: the
    # SBOM's and the release signature's passed an attestation made on the ref name at any
    # commit. A second set `c` on a line of its own.
    [before_the_tag_check | after_it] = commands
    refute before_the_tag_check =~ "--source-digest"
    refute before_the_tag_check =~ "release_commit"
    assert length(after_it) >= 3

    # From 1.1.0 each also steps into the page's own directory first (see the test on
    # where the blocks run), and the signature block fetches its documents before it takes
    # the commit: the commit is still taken in the same command, before the check.
    for command <- after_it do
      assert command =~ ~r/\Acd "\$\{s:\?\}" && /, command
      [head, _] = String.split(command, "gh attestation verify", parts: 2)
      assert head =~ ~r/&& c=\$\(release_commit "\$v"\) (?:\\\n +)?&& /, command
      assert command =~ ~s(--source-ref "refs/tags/v${v}" --source-digest "$c"), command
    end

    refute page =~ "c=$(git rev-parse"

    # Every job runs on an image named by version.
    refute wf =~ ~r/^\s+runs-on: [a-z]+-latest$/m
  end

  # The page's tag check is run here, as written, on tags planted in a scratch repository
  # under keys made for the test. Until 1.0.2 no test ran it, and a review of the candidate
  # found two ways through it by hand: a ref pointed at another release's signed tag object
  # (the object's own name was never read), and a tag carrying two signatures, where one key
  # gave GOODSIG and the named key, revoked, gave VALIDSIG. The check is a function that
  # prints the tag's commit when the tag passes and nothing when it does not, and each line
  # below says which it printed: what every later block hands `gh` as `--source-digest`.
  @tag :gpg
  @tag timeout: 120_000
  test "the page's tag check, run: one good signature by the named key, on a tag that names the release" do
    page = File.read!("docs/provenance.md")

    assert [check] =
             Regex.run(
               ~r/^release_commit\(\) \{[^\n]*\n(?:  [^\n]*\n)+\}\nc=\$\(release_commit "\$v"\) && echo [^\n]*\n/m,
               page
             )

    assert check =~ "NOT VERIFIED"

    # Under bash and under sh, as the blocks that call it are: the page says so, and a
    # last review found this one run under bash alone.
    for shell <- ["bash", "sh"] do
      dir = BeamMCP.TestTmp.dir!("tag-check")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "check.sh"), check)

      script = ~S"""
      set -u
      cd "$1" || exit 2
      export GNUPGHOME="$1/g" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
      mkdir -m 700 "$GNUPGHOME"
      key() {
        gpg --batch --quiet --passphrase '' --quick-generate-key "$1 <$2>" ed25519 sign never >/dev/null 2>&1
        gpg --batch --with-colons --list-keys "<$2>" 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}'
      }
      f=$(key Release release@example.invalid); b=$(key Other other@example.invalid)
      g1=$(key New new@example.invalid); g2=$(key Spare spare@example.invalid)
      [ -n "$f" ] && [ -n "$b" ] && [ -n "$g1" ] && [ -n "$g2" ] || { echo "no keys"; exit 2; }
      g="$g1|$g2"
      printf '#!/bin/sh\nexec gpg -u %s "$@"\n' "$b" > "$1/two"; chmod +x "$1/two"
      git init -q r >/dev/null 2>&1 && cd r || exit 2
      r=$PWD
      git config user.name probe; git config user.email probe@example.invalid
      printf 'defmodule M do\n  def project do\n    [\n      app: :beam_mcp,\n    ]\n  end\nend\n' > mix.exs
      git add mix.exs; git commit -q -m one
      git -c user.signingkey="$f" tag -s -m v1.0.1 v1.0.1 >/dev/null 2>&1 || { echo "no signed tag"; exit 2; }
      git commit -q --allow-empty -m two
      git update-ref refs/tags/v1.0.2 "$(git rev-parse refs/tags/v1.0.1)"
      git tag v1.0.3
      git tag -a -m v1.0.4 v1.0.4
      git -c user.signingkey="$b" tag -s -m v1.0.5 v1.0.5 >/dev/null 2>&1
      git -c gpg.program="$1/two" -c user.signingkey="$f" tag -s -m v1.0.6 v1.0.6 >/dev/null 2>&1
      git branch v1.0.7 >/dev/null 2>&1
      git -c user.signingkey="$g1" tag -s -m v1.1.0 v1.1.0 >/dev/null 2>&1
      git -c user.signingkey="$g2" tag -s -m v1.1.1 v1.1.1 >/dev/null 2>&1
      git -c user.signingkey="$f" tag -s -m v1.1.2 v1.1.2 >/dev/null 2>&1
      git -c user.signingkey="$g1" tag -s -m v1.0.10 v1.0.10 >/dev/null 2>&1
      sed -i 's/app: :beam_mcp,/app: :beam_mcp_signer,/' mix.exs; git commit -q -am sibling
      git -c user.signingkey="$f" tag -s -m v1.0.9 v1.0.9 >/dev/null 2>&1
      run() {
        v=$1
        (
          c=unset
          . "$3/check.sh" > "$3/out" 2>/dev/null
          t=$(git rev-parse -q --verify "refs/tags/v$v^{commit}" 2>/dev/null)
          if [ -z "$c" ]; then k=none; elif [ "$c" = "$t" ]; then k="the tag's"; else k=another; fi
          echo "$2 $(tail -1 "$3/out"), commit: $k"
        )
      }
      for n in 1 2 3 4 5 6 7 8 9; do run "1.0.$n" "before" "$1"; done
      for v in 1.1.0 1.1.1 1.1.2 1.0.10; do run "$v" "before" "$1"; done
      ( g=; run 1.1.0 "no key named" "$1" )
      sed 's/^:-----BEGIN/-----BEGIN/' "$GNUPGHOME/openpgp-revocs.d/$f.rev" | gpg --batch --quiet --import >/dev/null 2>&1
      ( f=; run 1.0.1 "no key named" "$1" )
      for n in 1 6; do run "1.0.$n" "revoked" "$1"; done
      gpgconf --kill gpg-agent >/dev/null 2>&1
      exit 0
      """

      {out, 0} = System.cmd(shell, ["-c", script, shell, dir], stderr_to_stdout: true)
      lines = String.split(out, "\n", trim: true)

      assert lines == [
               "before v1.0.1: signed by its key above, commit: the tag's",
               # A ref pointed at the signed tag object of v1.0.1.
               "before v1.0.2: NOT VERIFIED, commit: none",
               # A tag that is no object, one that is not signed, one signed by another key.
               "before v1.0.3: NOT VERIFIED, commit: none",
               "before v1.0.4: NOT VERIFIED, commit: none",
               "before v1.0.5: NOT VERIFIED, commit: none",
               # Two signatures, the named key's among them.
               "before v1.0.6: NOT VERIFIED, commit: none",
               # A branch of the name, and no tag at all.
               "before v1.0.7: NOT VERIFIED, commit: none",
               "before v1.0.8: NOT VERIFIED, commit: none",
               # A tag this key signed, under this name, on the other package's tree: the two
               # repositories' tags are signed by one key and named alike.
               "before v1.0.9: NOT VERIFIED, commit: none",
               # From 1.1.0 either of the two keys in `g` signs, and only they: the old key
               # cannot sign a new release, nor a new key an old one.
               "before v1.1.0: signed by its key above, commit: the tag's",
               "before v1.1.1: signed by its key above, commit: the tag's",
               "before v1.1.2: NOT VERIFIED, commit: none",
               "before v1.0.10: NOT VERIFIED, commit: none",
               # The reader's shell holds no fingerprint in `g`.
               "no key named v1.1.0: NOT VERIFIED, commit: none",
               # The reader's shell holds no fingerprint in `f`.
               "no key named v1.0.1: NOT VERIFIED, commit: none",
               # The named key revoked: its own tag, and the tag it signed beside another key.
               "revoked v1.0.1: NOT VERIFIED, commit: none",
               "revoked v1.0.6: NOT VERIFIED, commit: none"
             ],
             "#{shell}: #{out}"
    end
  end

  # The blocks that check an attestation, run as written, under bash and under sh, with `gh`,
  # `curl` and `elixir` planted on the path and `release_commit` planted as a function, so
  # that each step can be made to fail by itself. A review of the first cut of 1.0.2 ran
  # them by hand and found four ways on: `c` set on a line of its own, so a tag that failed
  # left `gh` an empty `--source-digest`; the SBOM written out whether or not its bundle had
  # verified; the release signature loop left with `break`, whose status is 0; and nothing
  # said when there was no document to check at all.
  @tag :jq
  @tag timeout: 120_000
  test "the page's blocks, run: past a step that failed nothing is checked, written or called verified" do
    page = File.read!(@page)
    [_, type] = Regex.run(~r/^t=(\S+)$/m, page)

    blocks =
      for [block] <-
            Regex.scan(~r/^```sh\n((?:(?!```)[^\n]*\n)*)```$/m, page, capture: :all_but_first),
          block =~ ~s("$c"),
          block =~ "gh attestation",
          do: block

    kinds = Enum.map(blocks, &kind/1)
    assert Enum.sort(kinds) == @kinds

    for {block, kind} <- Enum.zip(blocks, kinds), shell <- ["bash", "sh"] do
      note = "#{shell}, #{kind}:\n#{block}"

      # The tag does not pass: no attestation is asked for or checked, nothing is written.
      no_tag = run_block(block, type, shell, tag: "no")
      assert no_tag.asked == [], note
      assert no_tag.checked == [], note
      assert no_tag.tool == [], note
      assert no_tag.documents == [], note
      refute no_tag.out =~ ~r/verified|SBOM is in/, note

      # It passes: every check is of the version the block names, on that version's tag ref,
      # at the commit the tag check printed.
      good = run_block(block, type, shell, [])
      assert [v | tool_release] = good.versions, note
      assert tool_release == if(kind == :signature, do: [good.tool_release], else: []), note
      assert good.checked != [], note

      for line <- good.checked do
        assert line =~ "gh attestation verify #{@package}-#{v}.tar ", note

        assert line =~ ~r/ --source-ref refs\/tags\/v#{v} --source-digest #{good.commit}( |$)/,
               note

        assert line =~
                 " --signer-workflow ScriptKittyOS/#{@package}/.github/workflows/provenance.yml",
               note
      end

      # It was started in a clone of the kind a fork could carry: a link under every name a
      # block writes, and a tool of its own. Nothing was written through the links, and the
      # clone's tool did not run (until 1.1.0 every block wrote its files there).
      assert good.through_links == [], note
      refute Enum.any?(good.ran, &(&1 =~ "the clone's")), note

      no_check = run_block(block, type, shell, verify: "no")
      assert no_check.tool == [], note
      assert no_check.documents == [], note

      case kind do
        :plain ->
          :ok

        :sbom ->
          assert no_tag.out =~ "v#{v}: NOT VERIFIED", note
          assert no_check.out =~ "v#{v}: NOT VERIFIED", note
          refute no_check.out =~ "SBOM is in", note

          none = run_block(block, type, shell, bundles: 0)
          assert none.checked == [] and none.documents == [], note
          assert none.out =~ "v#{v}: NOT VERIFIED", note

          # The document written is the predicate of the one bundle that was checked.
          assert good.out =~ "v#{v}: the SBOM is in #{@package}-#{v}.cdx.json", note
          refute good.out =~ "NOT VERIFIED", note
          assert [{name, document}] = good.documents, note
          assert name == "#{@package}-#{v}.cdx.json", note
          assert document =~ ~r/\A\{\s*"planted":\s*1\s*\}\s*\z/, note
          assert [checked] = good.checked
          assert checked =~ " --bundle sbom.bundle.jsonl ", note

          # None verifies: each of the three is checked by itself, none is read, none is left.
          assert length(no_check.checked) == 3, note
          refute no_check.bundle_left, note

          # The newest bundle is not this tag's (a manual run of the workflow made it, as for
          # 0.13.0): the next that verifies is the one read. A first cut read the first line
          # alone and answered NOT VERIFIED for a genuine release (measured).
          later = run_block(block, type, shell, verify: "first-no")
          assert later.out =~ "v#{v}: the SBOM is in #{@package}-#{v}.cdx.json", note
          refute later.out =~ "NOT VERIFIED", note
          assert [{_, document}] = later.documents, note
          assert document =~ ~r/\A\{\s*"planted":\s*2\s*\}\s*\z/, note
          assert length(later.checked) == 2, note

        :signature ->
          assert no_tag.out =~ "v#{v}: NOT VERIFIED", note
          assert no_check.out =~ "v#{v}: NOT VERIFIED", note

          # Three documents of the type (and one of another, which is not handed over):
          # each goes to the tool, as attested, for this package and this version.
          assert good.out =~ "v#{v}: 3 release signature document(s) verified", note
          refute good.out =~ "NOT VERIFIED", note
          assert length(good.tool) == 3, note

          for {line, i} <- Enum.with_index(good.tool, 1) do
            assert line =~
                     ~r{\Aelixir tools/release_signature\.exs verify /\S+/\.release-check\.test/#{@package}-#{Regex.escape(v)}\.tar /\S+/\.release-check\.test/signature-#{i}\.statement\.json --package #{@package} --version #{Regex.escape(v)} --attested\z},
                   note
          end

          # The tool that ran, and the keys beside it, are those of a commit whose tag
          # passed: not the ones checked out, which a branch, a fork cloned by mistake or
          # an edit can make anything (a review ran the block in such a clone, and the
          # tree's own script printed the verdict).
          # And it ran with the directory it was extracted into as the current one, not
          # the clone: Erlang looks for code in the current directory before its own
          # libraries, so run from the clone, a `crypto.beam` at the clone's root is loaded
          # and run by the tool before it checks anything (measured so; a last review).
          # The two files it is handed are the clone's, by their full paths.
          assert good.ran ==
                   List.duplicate(
                     "the tool at the checked commit, keys checked.pem, from the tool's directory, both files found, under the reader's home",
                     3
                   ),
                 note

          # That release's tag does not pass: nothing is checked and no tool is run.
          no_tool_tag = run_block(block, type, shell, tool_tag: "no")
          assert no_tool_tag.checked == [] and no_tool_tag.tool == [], note
          assert no_tool_tag.out =~ "v#{v}: NOT VERIFIED", note
          refute no_tool_tag.out =~ "verified\n", note

          # Its commit holds no tool: the one checked out is not run in its place.
          no_tool = run_block(block, type, shell, tool_commit: :without)
          assert no_tool.tool == [], note
          assert no_tool.out =~ "v#{v}: NOT VERIFIED", note
          refute no_tool.out =~ "verified\n", note

          # The tool refuses the second of three: the third is not read, and the verdict
          # is not a pass.
          second = run_block(block, type, shell, tool: "second")
          assert length(second.tool) == 2, note
          assert second.out =~ "v#{v}: NOT VERIFIED", note
          refute second.out =~ "verified\n", note

          # No document of the type is attested: that is not a pass either.
          none = run_block(block, type, shell, bundles: 0)
          assert none.tool == [], note
          assert none.out =~ "v#{v}: NOT VERIFIED", note
          refute none.out =~ "verified\n", note
      end
    end
  end

  # A reader pastes these blocks into the shell they type in. zsh's manual gives the option
  # INTERACTIVE_COMMENTS as "Allow comments even in interactive shells" and marks it set by
  # default in its ksh and sh emulations only, so zsh as itself allows none in a shell that
  # is typed into (read, zsh.sourceforge.io/Doc/Release/Options.html). What it then does
  # with a `#` and the words after it is not measured (no zsh on the seats that run this):
  # by the shell's grammar they are words of the command, and `w=1.0.2   # ...` would set
  # `w` for a command named `#` and not in the shell. So no block has a comment.
  test "no command block on the page carries a comment" do
    blocks =
      Regex.scan(~r/^```sh\n((?:(?!```)[^\n]*\n)*)```$/m, File.read!(@page),
        capture: :all_but_first
      )

    assert length(blocks) > 5

    for [block] <- blocks, line <- String.split(block, "\n") do
      refute line =~ ~r/(^|\s)#/, line
    end
  end

  # The signature block takes the tool and the keys from the release the page names as `w`.
  # A key that is deleted from `release-keys/` (see the page on a key believed compromised)
  # is gone for a reader of that block only once `w` names a release made after the
  # deletion, so `w` moves with every release: it is never older than the package this
  # page ships with.
  test "the release whose tool and keys the signature block runs is not older than this package" do
    assert [[_, w]] = Regex.scan(~r/^w=(\S+)$/m, File.read!(@page))
    assert Version.compare(w, Mix.Project.config()[:version]) != :lt, w
  end

  # Every `elixir` a block runs is the extracted tool, from the tool's own directory (the
  # block test above runs the first; the `statement` line further down is run by no test,
  # and this holds its shape).
  test "no block runs elixir with the clone as its directory" do
    lines =
      for [block] <-
            Regex.scan(~r/^```sh\n((?:(?!```)[^\n]*\n)*)```$/m, File.read!(@page),
              capture: :all_but_first
            ),
          line <- String.split(block, "\n"),
          line =~ ~r/\belixir\b/,
          do: String.trim(line)

    assert [verify, statement] = lines

    assert verify =~
             ~r/\A\(cd "\$tool" && elixir tools\/release_signature\.exs verify "\$s\//,
           verify

    # The `statement` line stands in a block of its own, which a reader may run in a shell
    # where `tool` was never set: `cd ""` stays where it is (bash and dash, measured), and
    # the tool of the clone would run. `${tool:?}` ends the line there instead. A first cut
    # of this test took either spelling on either line.
    assert statement =~
             ~r/\A\(cd "\$\{tool:\?\}" && elixir tools\/release_signature\.exs statement "\$\{s:\?\}\//,
           statement
  end

  # Every run of the signature block that gets as far as the tool makes a directory under
  # the reader's home, whatever its verdict, and the page gives one command that removes
  # them all.
  # The two spellings are held together here: a first cut removed the last one alone.
  test "the directories the blocks make are the ones the page says to remove" do
    page = File.read!(@page)
    assert page =~ ~S[s=$(mktemp -d "$HOME/.release-check.XXXXXX") && cd "$s"]
    assert page =~ ~S[tool=$(mktemp -d "${s:?}/tool.XXXXXX")]
    assert page =~ ~S[`rm -rf "$HOME"/.release-check.*`]
    refute page =~ ~S[rm -r "${tool:?}"]
  end

  # Every block runs in the directory the first one made, and reads only the repository the
  # tag block made there: a clone the reader has (a fork, another branch, a tree someone else
  # wrote to) is not where any block writes, and its `.git/config`, which git obeys for any
  # command run in it, is never read. So every command line of a block, outside a function's
  # body and a line's continuation, steps into `$s` first, or into the tool's directory, and
  # every git command names its repository. Two lines are let be: the one at the top that
  # describes what CI and the publisher run, in the repository they release from, and the tag
  # check's verdict, which writes nothing and reads only the page's repository.
  test "every block steps into the directory the first one made, and git reads only the page's repository" do
    blocks =
      Regex.scan(~r/^```sh\n((?:(?!```)[^\n]*\n)*)```$/m, File.read!(@page),
        capture: :all_but_first
      )

    commands =
      for [block] <- blocks,
          {line, continued?, in_function?} <- lines_of(block),
          not continued?,
          not in_function?,
          not (line =~ ~r/\A[a-z]+=('[^']*'|"\$\{s:\?\}\/repo"|[^\s$'"]*)\z/),
          not (line =~ ~r/\A[a-z_]+\(\) \{\z/),
          line != "tools/release_tarball.sh v0.11.0 beam_mcp-0.11.0.tar",
          not String.starts_with?(line, ~S[c=$(release_commit "$v") && echo "v${v}: signed]),
          do: line

    assert length(commands) >= 8

    for line <- commands do
      assert line =~
               ~r/\A(cd "\$\{s:\?\}" && |\(cd "\$\{tool:\?\}" && |s=\$\(mktemp -d "\$HOME\/\.release-check\.XXXXXX"\) && cd "\$s" )/,
             line
    end

    for [block] <- blocks,
        line <- String.split(block, "\n"),
        [_, word] <- Regex.scan(~r/\bgit (\S+)/, line) do
      assert word == "-C" or line =~ ~r/git init -q "\$r"/, line
    end
  end

  # Each line of a block, with whether it continues the line before and whether it lies in a
  # function's body.
  defp lines_of(block) do
    {lines, _, _} =
      block
      |> String.split("\n", trim: true)
      |> Enum.reduce({[], false, false}, fn line, {acc, continued?, in_function?} ->
        opens? = line =~ ~r/\A[a-z_]+\(\) \{\z/
        closes? = line == "}"
        entry = {line, continued?, in_function?}
        {[entry | acc], String.ends_with?(line, "\\"), (in_function? or opens?) and not closes?}
      end)

    Enum.reverse(lines)
  end

  # The rebuild blocks, run as written, under bash and under sh: the tree built and the
  # script that builds it are the commit the tag check printed, checked out in the page's
  # own repository, and nothing in the clone the reader started from is run or written.
  # Until 1.1.0 the block ran `tools/release_tarball.sh` as the clone had it (a review ran
  # it in a clone whose script differed, and that script built the tarball).
  test "the page's rebuild blocks, run: the checked commit's script builds, from the page's repository" do
    blocks =
      for [block] <-
            Regex.scan(~r/^```sh\n((?:(?!```)[^\n]*\n)*)```$/m, File.read!(@page),
              capture: :all_but_first
            ),
          block =~ "release_tarball.sh",
          block =~ ~s("$c"),
          do: block

    assert length(blocks) == 2

    for block <- blocks, shell <- ["bash", "sh"] do
      note = "#{shell}:\n#{block}"

      v =
        case Regex.run(~r/^v=(\S+)$/m, block) do
          [_, v] -> v
          nil -> "9.9.9"
        end

      hex =
        case Regex.run(~r/RELEASE_HEX=(\S+)/, block) do
          [_, hex] -> hex
          nil -> ""
        end

      good = run_rebuild(block, shell, tag: "ok")

      assert good.scripts == [
               "the checked commit's script: #{good.commit} #{good.s}/rebuilt-#{v}.tar, from the page's repository, RELEASE_HEX=#{hex}"
             ],
             note

      if hex != "" do
        # Into a MIX_HOME of the page's own: a version manager keeps one Hex for each
        # Elixir, and a first cut replaced the reader's (measured, asdf).
        assert good.mix == [
                 "mix local.hex #{hex} --force, in the page's repository, MIX_HOME in the page's directory"
               ],
               note
      else
        assert good.mix == [], note
      end

      assert good.through_links == [], note

      none = run_rebuild(block, shell, tag: "no")
      assert none.scripts == [] and none.mix == [], note
      assert none.through_links == [], note
    end
  end

  defp run_rebuild(block, shell, opts) do
    dir = BeamMCP.TestTmp.dir!("page-rebuild")
    s = Path.join([dir, "home", ".release-check.test"])
    r = Path.join(s, "repo")
    for sub <- ["bin", "work", "victim"], do: File.mkdir_p!(Path.join(dir, sub))
    File.mkdir_p!(r)
    on_exit(fn -> File.rm_rf!(dir) end)

    script = fn who ->
      "#!/bin/sh\necho \"#{who}: $1 $2, from $(if [ \"$(pwd -P)\" = \"$(cd \"$REPO\" && pwd -P)\" ]; then echo \"the page's repository\"; else pwd -P; fi), RELEASE_HEX=${RELEASE_HEX:-}\" >> \"$LOG\"\n"
    end

    git = fn args ->
      {out, 0} =
        System.cmd(
          "git",
          ["-c", "user.name=p", "-c", "user.email=p@example.invalid"] ++
            ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] ++ args,
          cd: r,
          stderr_to_stdout: true,
          env: [
            {"GIT_CONFIG_GLOBAL", "/dev/null"},
            {"GIT_CONFIG_SYSTEM", "/dev/null"},
            {"GIT_CEILING_DIRECTORIES", dir}
          ]
        )

      String.trim(out)
    end

    tool = Path.join([r, "tools", "release_tarball.sh"])
    git.(["init", "-q", "."])
    File.mkdir_p!(Path.dirname(tool))
    File.write!(tool, script.("the checked commit's script"))
    File.chmod!(tool, 0o755)
    git.(["add", "-A"])
    git.(["commit", "-q", "-m", "checked"])
    commit = git.(["rev-parse", "HEAD"])
    File.write!(tool, script.("HEAD's script"))
    git.(["commit", "-q", "-am", "head"])

    # The clone the reader starts from: its own script, and a link under the name the block
    # writes.
    clone_tool = Path.join([dir, "work", "tools", "release_tarball.sh"])
    File.mkdir_p!(Path.dirname(clone_tool))
    File.write!(clone_tool, script.("the clone's script"))
    File.chmod!(clone_tool, 0o755)

    for name <- ["rebuilt-9.9.9.tar", "rebuilt-0.13.0.tar"],
        do: File.ln_s!(Path.join([dir, "victim", name]), Path.join([dir, "work", name]))

    File.write!(Path.join([dir, "bin", "mix"]), ~S"""
    #!/bin/sh
    if [ "$(pwd -P)" = "$(cd "$REPO" && pwd -P)" ]; then w="the page's repository"; else w=$(pwd -P); fi
    case "${MIX_HOME:-}" in "$HOME"/.release-check.test/*) m="MIX_HOME in the page's directory" ;; *) m="MIX_HOME ${MIX_HOME:-unset}" ;; esac
    echo "mix $*, in $w, $m" >> "$LOG"
    """)

    File.chmod!(Path.join([dir, "bin", "mix"]), 0o755)
    File.write!(Path.join(dir, "block.sh"), block)

    harness = ~S"""
    cd "$1/work" || exit 2
    PATH="$1/bin:$PATH"; LOG="$1/log"; HOME="$1/home"; GIT_CEILING_DIRECTORIES="$1"
    GIT_CONFIG_GLOBAL=/dev/null; GIT_CONFIG_SYSTEM=/dev/null
    export PATH LOG HOME GIT_CEILING_DIRECTORIES GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM REPO
    : > "$LOG"
    v=9.9.9
    s="$HOME/.release-check.test"; r="$s/repo"
    release_commit() { [ "$TAG" = ok ] && echo "$COMMIT"; }
    . "$1/block.sh" > "$1/out" 2>&1
    exit 0
    """

    env = [{"TAG", opts[:tag]}, {"COMMIT", commit}, {"REPO", r}]
    {_, 0} = System.cmd(shell, ["-c", harness, shell, dir], env: env, stderr_to_stdout: true)
    log = dir |> Path.join("log") |> File.read!() |> String.split("\n", trim: true)

    %{
      s: s,
      commit: commit,
      scripts: Enum.filter(log, &(&1 =~ "script:")),
      mix: Enum.filter(log, &String.starts_with?(&1, "mix ")),
      through_links: File.ls!(Path.join(dir, "victim"))
    }
  end

  defp kind(block) do
    cond do
      block =~ "gh attestation download" -> :sbom
      block =~ "signatures_checked" -> :signature
      true -> :plain
    end
  end

  defp tool_release(block) do
    case Regex.run(~r/^w=(\S+)/m, block) do
      [_, release] -> release
      nil -> "none"
    end
  end

  # What the planted commands are told: every one passes unless an option names it.
  defp planted(opts, {without, checked}) do
    opts = Keyword.merge([tag: "ok", verify: "ok", tool: "ok", bundles: 3, tool_tag: "ok"], opts)

    [
      {"TAG", opts[:tag]},
      {"VERIFY", opts[:verify]},
      {"TOOL", opts[:tool]},
      {"BUNDLES", to_string(opts[:bundles])},
      {"TOOL_TAG", opts[:tool_tag]},
      {"TOOL_COMMIT", if(opts[:tool_commit] == :without, do: without, else: checked)}
    ]
  end

  # A clone in `dir/work` of three commits: one with no tool, one whose tool and key are
  # "checked", and HEAD with its own; then an edited tool and one more key in the working
  # tree. Answers the first two commits.
  defp planted_clone(dir, work) do
    git = fn args ->
      {out, 0} =
        System.cmd(
          "git",
          ["-c", "user.name=p", "-c", "user.email=p@example.invalid"] ++
            ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] ++ args,
          cd: work,
          stderr_to_stdout: true,
          env: [
            {"GIT_CONFIG_GLOBAL", "/dev/null"},
            {"GIT_CONFIG_SYSTEM", "/dev/null"},
            {"GIT_CEILING_DIRECTORIES", dir}
          ]
        )

      String.trim(out)
    end

    tree = fn tool, key ->
      for {path, text} <- [
            {"tools/release_signature.exs", tool <> "\n"},
            {"tools/release_signature.lock", "lock\n"},
            {"release-keys/#{key}.pem", "key\n"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(work, path)))
        File.write!(Path.join(work, path), text)
      end
    end

    committed = fn message ->
      git.(["add", "-A"])
      git.(["commit", "-q", "-m", message])
      git.(["rev-parse", "HEAD"])
    end

    git.(["init", "-q", "."])
    File.write!(Path.join(work, "README"), "no tool yet\n")
    without = committed.("no tool")
    tree.("the tool at the checked commit", "checked")
    File.rm!(Path.join(work, "README"))
    checked = committed.("checked")
    File.rm!(Path.join(work, "release-keys/checked.pem"))
    tree.("the tool at HEAD", "head")
    committed.("head")
    tree.("the tool in the working tree", "untracked")

    {without, checked}
  end

  # One block, sourced by `shell` in a directory of its own. `tag: "no"` makes the planted
  # `release_commit` fail, `verify: "no"` makes `gh attestation verify` fail, `tool:` is
  # "second" (the planted `elixir` refuses its second call) and `bundles:` is how many
  # attestations of the type the planted `gh` hands back; `verify: "first-no"` fails the
  # check of the first of them alone. The directory is a clone of three
  # commits: one with no tool, one whose tool and key are "checked", and HEAD, whose tool
  # and key are its own; the working tree has an edited tool and one more key. The block's
  # `w` names the release whose tool it runs: `tool_tag: "no"` fails that tag's check, and
  # `tool_commit: :without` has it name the commit with no tool.
  defp run_block(block, type, shell, opts) do
    dir = BeamMCP.TestTmp.dir!("page-block")
    s = Path.join([dir, "home", ".release-check.test"])
    for sub <- ["bin", "work", "victim"], do: File.mkdir_p!(Path.join(dir, sub))
    File.mkdir_p!(Path.join(s, "repo"))
    on_exit(fn -> File.rm_rf!(dir) end)

    # The clone the reader starts from, of the kind a fork could carry: a tool of its own, and
    # a link under every name a block writes.
    File.mkdir_p!(Path.join([dir, "work", "tools"]))
    File.write!(Path.join([dir, "work", "tools", "release_signature.exs"]), "the clone's tool\n")
    File.mkdir_p!(Path.join([dir, "work", "release-keys"]))

    for name <-
          ["#{@package}-9.9.9.tar", "#{@package}-9.9.9.cdx.json", "sbom.bundle.jsonl"] ++
            ["signature.bundle.jsonl", "signature-1.statement.json", "statement.txt"],
        do: File.ln_s!(Path.join([dir, "victim", name]), Path.join([dir, "work", name]))

    commit = "0123456789abcdef0123456789abcdef01234567"
    tool_release = tool_release(block)

    # Bundles told apart by their predicate ({"planted": n}), so a check can fail for one.
    bundle = fn predicate_type, n ->
      statement = ~s({"predicateType":"#{predicate_type}","predicate":{"planted":#{n}}})
      ~s({"dsseEnvelope":{"payload":"#{Base.encode64(statement)}"}}\n)
    end

    for n <- 1..5, do: File.write!(Path.join(dir, "bundle-#{n}"), bundle.(type, n))
    File.write!(Path.join(dir, "other"), bundle.("https://example.invalid/another-type", 1))
    File.write!(Path.join(dir, "block.sh"), block)

    stubs = %{
      "gh" => ~S"""
      #!/bin/sh
      echo "gh $*" >> "$LOG"
      bundles() { n=0; while [ "$n" -lt "$BUNDLES" ]; do n=$((n + 1)); cat "$PLANT/bundle-$n"; done; }
      bundle_arg() { prev=; for a; do [ "$prev" = --bundle ] && echo "$a"; prev=$a; done; }
      case "$1 $2" in
        "attestation verify")
          case "$VERIFY" in
            ok) exit 0 ;;
            first-no) b=$(bundle_arg "$@"); [ -n "$b" ] && ! cmp -s "$b" "$PLANT/bundle-1" ;;
            *) exit 1 ;;
          esac ;;
        "attestation download") [ "$BUNDLES" -gt 0 ] && bundles > "sha256:$(sha256sum "$3" | cut -d' ' -f1).jsonl" ;;
        api\ *) bundles; cat "$PLANT/other" ;;
        *) exit 2 ;;
      esac
      """,
      "curl" => ~S"""
      #!/bin/sh
      echo "curl $*" >> "$LOG"
      for a; do last=$a; done
      printf 'planted\n' > "${last##*/}"
      """,
      # It reads its standard input to the end, as the VM did on OTP 27: a loop that hands
      # it the list of bundles loses the rest of them.
      "elixir" => ~S"""
      #!/bin/sh
      cat > /dev/null
      echo "elixir $*" >> "$LOG"
      if [ -e .git ]; then from="the clone"; elif [ -f tools/release_signature.exs ]; then from="the tool's directory"; else from="elsewhere"; fi
      if [ -f "$3" ] && [ -f "$4" ]; then found="both files found"; else found="a file not found"; fi
      home=$(cd "$HOME" && pwd -P)
      case "$(pwd -P)" in "$home"/.release-check.*) where="under the reader's home" ;; *) where="outside the reader's home" ;; esac
      echo "ran $(cat "$1"), keys $(ls "$(dirname "$1")/../release-keys" | tr '\n' ' ' | sed 's/ $//'), from $from, $found, $where" >> "$LOG"
      n=$(($(cat "$PLANT/calls" 2>/dev/null || echo 0) + 1)); echo "$n" > "$PLANT/calls"
      case "$TOOL" in ok) exit 0 ;; second) [ "$n" -ne 2 ] ;; *) exit 1 ;; esac
      """
    }

    for {name, text} <- stubs do
      path = Path.join([dir, "bin", name])
      File.write!(path, text)
      File.chmod!(path, 0o755)
    end

    harness = ~S"""
    cd "$1/work" || exit 2
    PATH="$1/bin:$PATH"; LOG="$1/log"; PLANT="$1"; GIT_CEILING_DIRECTORIES="$1"; HOME="$1/home"
    export PATH LOG PLANT GIT_CEILING_DIRECTORIES HOME
    : > "$LOG"
    v=9.9.9
    s="$HOME/.release-check.test"; r="$s/repo"
    release_commit() {
      echo "release_commit $1" >> "$LOG"
      if [ "$1" = "$TOOL_RELEASE" ]; then [ "$TOOL_TAG" = ok ] && echo "$TOOL_COMMIT"
      else [ "$TAG" = ok ] && echo "$COMMIT"; fi
    }
    . "$1/block.sh"
    exit 0
    """

    env = [
      {"COMMIT", commit},
      {"TOOL_RELEASE", tool_release}
      | planted(opts, planted_clone(dir, Path.join(s, "repo")))
    ]

    # The tarball an earlier block fetched: gh names its download by the tarball's digest.
    File.write!(Path.join(s, "#{@package}-9.9.9.tar"), "planted\n")
    {out, 0} = System.cmd(shell, ["-c", harness, shell, dir], env: env, stderr_to_stdout: true)
    log = dir |> Path.join("log") |> File.read!() |> String.split("\n", trim: true)

    %{
      out: out,
      commit: commit,
      versions: for("release_commit " <> v <- log, uniq: true, do: v),
      asked: Enum.filter(log, &String.starts_with?(&1, "gh attestation download ")),
      checked: Enum.filter(log, &String.starts_with?(&1, "gh attestation verify ")),
      tool: Enum.filter(log, &String.starts_with?(&1, "elixir ")),
      ran: for("ran " <> what <- log, do: what),
      bundle_left: File.exists?(Path.join(s, "sbom.bundle.jsonl")),
      through_links: File.ls!(Path.join(dir, "victim")),
      tool_release: tool_release,
      documents:
        for(
          name <- File.ls!(s),
          name =~ ~r/\.cdx\.json$/,
          do: {name, File.read!(Path.join(s, name))}
        )
    }
  end

  # Every `run:` of a workflow: a block (`run: |` and the lines indented under it) or one line.
  defp scripts(wf) do
    lines = wf |> String.split("\n") |> Enum.with_index(1)

    Enum.flat_map(lines, fn {line, n} ->
      case Regex.run(~r/^(\s*)(- )?run: (.*)$/, line) do
        [_, indent, dash, "|" <> _] ->
          [{block(lines, n, String.length(indent) + String.length(dash)), n}]

        [_, _indent, _dash, one_line] ->
          [{one_line, n}]

        nil ->
          []
      end
    end)
  end

  # The lines after line `n` that are blank or indented deeper than `depth`.
  defp block(lines, n, depth) do
    lines
    |> Enum.drop(n)
    |> Enum.take_while(fn {l, _} ->
      String.trim(l) == "" or String.length(l) - String.length(String.trim_leading(l)) > depth
    end)
    |> Enum.map_join("\n", &elem(&1, 0))
  end

  test "the sign job signs only a claimed release, in the release-signing environment, through OIDC, and checks what a consumer downloads" do
    wf = File.read!(@workflow)
    [_, attest] = String.split(wf, ~r/^  attest:$/m, parts: 2)
    [attest, sign] = String.split(attest, ~r/^  sign:$/m, parts: 2)
    [sign, check] = String.split(sign, ~r/^  check-signature:$/m, parts: 2)

    # The attest job decides whether the run claims a release, and the sign job runs only then:
    # after the tarball has been held to hex.pm's bytes, never on a branch head.
    assert attest =~ "claimed: ${{ steps.build.outputs.claimed }}"

    # The hex.pm step's CLAIMED (run above with each value) is the build step's answer, which is
    # true only on a tag's own run or a manual run given a release tag, never a constant.
    assert attest =~ "CLAIMED: ${{ steps.build.outputs.claimed }}"
    assert attest =~ ~s|"${GITHUB_SHA}") claimed="${{ github.ref_type == 'tag' }}" ;;|
    assert attest =~ ~s|v*) git rev-parse --verify --quiet "refs/tags/${ref}"|
    assert sign =~ ~r/^    needs: attest$/m

    assert sign =~
             ~r/^    if: needs.attest.outputs.claimed == 'true' && inputs.mode != 'check-only'$/m

    assert sign =~ ~r/^    environment: release-signing$/m
    assert sign =~ ~r/^      id-token: write$/m

    # No stored AWS credential: the OIDC token is exchanged in the signing step for a session
    # of the role, whose ARN is an environment secret. The keys are named by alias.
    refute wf =~ ~r/AWS_ACCESS_KEY_ID:|secrets\.AWS_/
    assert sign =~ "secrets.RELEASE_SIGNING_ROLE_ARN"
    assert sign =~ "audience=sts.amazonaws.com"
    assert sign =~ "assume-role-with-web-identity"
    assert sign =~ "--duration-seconds 900"
    refute sign =~ ~r/arn:aws:/
    assert sign =~ "RELEASE_KEY_MLDSA87: alias/company-release-beam-mcp-ml-dsa-87"
    assert sign =~ "RELEASE_KEY_P384: alias/company-release-beam-mcp-p384"

    # Signed by the published signer and the document attested. The consumer's check is its own
    # job, holding no signing credential: it runs after a signature, or alone (`mode:
    # check-only`) against a release already signed, and fetches and verifies the way
    # docs/provenance.md tells a consumer to. GitHub's attestation search refuses a predicate type
    # it does not know (HTTP 422, measured on the first signing run), so the check selects by type
    # after fetching, and verifies the Sigstore bundle with --bundle.
    assert sign =~ ~s(tools/release_signature.exs sign "${TARBALL}" beam_mcp "${VERSION}")
    assert sign =~ "predicate-path: ${{ env.SIGNATURE }}"
    refute sign =~ "GH_TOKEN"
    assert check =~ ~r/^    needs: \[attest, sign\]$/m
    assert check =~ "needs.sign.result == 'success'"
    assert check =~ "needs.sign.result == 'skipped' && inputs.mode == 'check-only'"
    refute check =~ ~r/id-token|environment:|secrets\./
    refute check =~ "gh attestation download"
    assert check =~ ".predicateType == $t"
    assert check =~ "--bundle signature.bundle.jsonl"

    assert check =~
             ~s(tools/release_signature.exs verify "${TARBALL}" "signature-${i}.statement.json")

    # The tool is handed the statement as it was attested: nothing takes the predicate out
    # on the way (jq keeps the last of two equal keys, and the tool refuses a repeat).
    assert check =~ ~s(--package "${PACKAGE}" --version "${VERSION}" --attested)
    refute check =~ ~s(jq '.predicate')
    refute File.read!("docs/provenance.md") =~ ~s(jq '.predicate' > signature)
    # The check binds the release it expects, so a genuine older release cannot pass for this one.
    assert check =~ ~s(--package "${PACKAGE}" --version "${VERSION}")
    assert check =~ "PACKAGE: beam_mcp\n"
    assert File.read!("docs/provenance.md") =~ ~s(--package beam_mcp --version "${v}")

    page = File.read!("docs/provenance.md")
    [_, type] = Regex.run(~r/PREDICATE_TYPE: (\S+)/, sign)
    assert check =~ "PREDICATE_TYPE: " <> type
    assert page =~ "--bundle signature.bundle.jsonl"
    assert page =~ type

    assert type ==
             "https://github.com/ScriptKittyOS/beam_mcp/blob/main/docs/provenance.md#the-release-signature"

    assert page =~ "## The release signature"

    # The tool, its lock and this page name one signer version: a bump that moves one and not
    # the others would install a version nobody pinned, or tell the reader the wrong one.
    script = File.read!("tools/release_signature.exs")

    [_, pinned] =
      Regex.run(~r/^Mix\.install\(\[\{:beam_mcp_signer, "== (\d+\.\d+\.\d+)"\}\],$/m, script)

    assert File.read!("tools/release_signature.lock") =~
             ~s("beam_mcp_signer": {:hex, :beam_mcp_signer, "#{pinned}")

    assert script =~ "# THE TOOL is beam_mcp_signer #{pinned} from hex.pm"
    assert page =~ "The tool is `beam_mcp_signer` `#{pinned}` from hex.pm"
    assert Version.match?(pinned, "~> 1.0")
  end

  test "release-keys/ holds exactly the two release keys, each named by its fingerprint, and the page lists them" do
    assert_key_pair("release-keys")
  end

  # The standby pair signs revocation lists and nothing else; `verify` reads only the top of
  # release-keys/, so a key here is never taken for a release.
  test "release-keys/standby/ holds exactly the standby pair, named and listed the same way" do
    assert_key_pair("release-keys/standby")
    page = File.read!("docs/provenance.md")
    assert page =~ "74a4fa184245df93bf7aa55432aca80f7abd59374e23fcd53a1d8676e46e5ecc"
    assert page =~ "07663cdebbea508dbc3137a566a50e072b8333ee1d50f965cfd1a4d5a5648215"
  end

  defp assert_key_pair(dir) do
    page = File.read!("docs/provenance.md")

    keys =
      for path <- Path.wildcard(Path.join(dir, "*.pem")) do
        [{:SubjectPublicKeyInfo, der, :not_encrypted}] = :public_key.pem_decode(File.read!(path))
        fp = :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)

        [_, scheme, prefix] =
          Regex.run(~r/^([a-z0-9_]+)-([0-9a-f]{16})\.pem$/, Path.basename(path))

        assert String.starts_with?(fp, prefix), "#{path} is not named by its fingerprint #{fp}"
        assert page =~ fp, "docs/provenance.md does not list #{path}'s fingerprint #{fp}"
        {scheme, byte_size(der)}
      end

    # ML-DSA-87's SubjectPublicKeyInfo is 2,614 bytes (RFC 9881), P-384's 120.
    assert Enum.sort(keys) == [{"ecdsa_p384_sha384", 120}, {"mldsa87", 2614}]
  end

  test "the README and the page make the claim, and the page names the measurements" do
    readme = File.read!("README.md")
    page = File.read!("docs/provenance.md")
    assert readme =~ "tools/release_tarball.sh"
    assert readme =~ "gh attestation verify"
    assert page =~ "tools/release_tarball.sh"
    assert page =~ "tar.umask=022"
    assert Mix.Project.config()[:docs][:extras] |> Enum.member?("docs/provenance.md")
  end

  @tag timeout: 120_000
  test "the canonical tarball is canonical by structure: every entry 644, the order the sorted expansion of files:, the sha256 the checksum hex prints" do
    dir =
      BeamMCP.TestTmp.dir!("beam_mcp-provenance")

    File.mkdir_p!(dir)
    out = Path.join(dir, "canonical.tar")

    try do
      # Built the way CI and the publisher build it, from a commit: the tree this run reads,
      # which is HEAD on a clean checkout (CI's case). Where tracked files differ from HEAD's,
      # or a file is staged (the pre-commit hook's case, before the commit exists), it is
      # HEAD with those changes, so a commit that adds a packaged file is checked with that
      # file rather than refused for it. The lock's dependencies are the tree's own (the
      # script resolves them). Under whatever Hex this machine has: the structure is the claim
      # here, and the pin is the next test's. RELEASE_HEX is the script's own override, set to
      # the installed version.
      rev = tree_commit(dir)

      {log, 0} =
        System.cmd("bash", ["tools/release_tarball.sh", rev, out],
          stderr_to_stdout: true,
          env: [{"RELEASE_HEX", installed_hex()}]
        )

      [_, printed] = Regex.run(~r/Package checksum: ([0-9a-f]{64})/, log)
      sha = :crypto.hash(:sha256, File.read!(out)) |> Base.encode16(case: :lower)
      assert sha == printed, "the tarball's sha256 is not the package checksum hex printed"

      {:ok, outer} = :erl_tar.extract(String.to_charlist(out), [:memory])
      {_, contents} = List.keyfind(outer, ~c"contents.tar.gz", 0)
      {:ok, inner} = :erl_tar.table({:binary, contents}, [:compressed, :verbose])

      entries =
        for {name, :regular, _size, _mtime, mode, _uid, _gid} <- inner,
            do: {to_string(name), mode}

      modes = entries |> Enum.map(fn {_, m} -> Bitwise.band(m, 0o777) end) |> Enum.uniq()
      assert modes == [0o644], "entry modes are #{inspect(modes, base: :octal)}, not 644 alone"

      # The order is the Hex that built it, read from the build's own line. Up to Hex 2.5.1 a
      # glob's files came in Path.wildcard's order, sorted, and the globs in files: order (a
      # directory in files: would be readdir order and fail here on some machine). From Hex
      # 2.5.2 (hex_core 0.20) the tarball's entries are sorted by name whatever files: says --
      # measured 2026-10-19, the change that put this test red on every pull request.
      [_, hex] = Regex.run(~r/built with Hex ([0-9][0-9.]*)/, log)

      # The globs expanded over the files that commit holds: an untracked file a glob reaches
      # is in no build.
      {listed, 0} = System.cmd("git", ["ls-tree", "-r", "--name-only", rev])
      tracked = listed |> String.split("\n", trim: true) |> MapSet.new()

      globbed =
        Enum.map(Mix.Project.config()[:package][:files], fn glob ->
          glob |> Path.wildcard() |> Enum.filter(&MapSet.member?(tracked, &1)) |> Enum.sort()
        end)

      expected =
        if Version.compare(hex, "2.5.2") == :lt,
          do: Enum.concat(globbed),
          else: globbed |> Enum.concat() |> Enum.sort()

      assert Enum.map(entries, &elem(&1, 0)) == expected
      assert length(expected) >= 39

      # A non-ASCII name is written in the machine's locale encoding (Erlang's native name
      # encoding is latin1 under LC_ALL=C, utf8 otherwise -- a review lane measured two
      # checksums for one such file), so the canonical bytes hold only while every name is ASCII.
      non_ascii =
        Enum.reject(expected, fn name ->
          name == for(<<c <- name>>, c < 128, into: "", do: <<c>>)
        end)

      assert non_ascii == [], "packaged names that are not ASCII: #{inspect(non_ascii)}"
    after
      File.rm_rf!(dir)
    end
  end

  test "the release script builds only with the Hex tools/hex-version names, and says how to get it" do
    # The pin is what makes the publisher's checksum and CI's attested one the same bytes. A
    # version no machine has stands in for "not the pinned one", so this holds on any machine.
    pinned = "tools/hex-version" |> File.read!() |> String.trim()
    assert Version.parse!(pinned)

    dir = BeamMCP.TestTmp.dir!("beam_mcp-hexpin")
    on_exit(fn -> File.rm_rf!(dir) end)
    out = Path.join(dir, "out.tar")

    {log, status} =
      System.cmd("bash", ["tools/release_tarball.sh", "HEAD", out],
        stderr_to_stdout: true,
        env: [{"RELEASE_HEX", "0.0.1"}]
      )

    assert status == 3
    assert log =~ "this build needs Hex 0.0.1"
    assert log =~ "mix local.hex 0.0.1 --force"
    refute File.exists?(out)

    # Without the override the script reads tools/hex-version itself: on a machine whose Hex is
    # the pinned one it builds and says so; on any other it refuses naming the pinned version.
    # Either way the version in the outcome is the file's, which a substring match on the
    # script's text could not show.
    {log, status} =
      System.cmd("bash", ["tools/release_tarball.sh", "HEAD", out],
        stderr_to_stdout: true,
        env: [{"RELEASE_HEX", nil}]
      )

    if installed_hex() == pinned do
      assert status == 0
      assert log =~ "built with Hex #{pinned}"
    else
      assert status == 3
      assert log =~ "this build needs Hex #{pinned}"
    end

    File.rm(out)

    script = File.read!("tools/release_tarball.sh")
    assert script =~ "tools/hex-version"
    # CI reads the pin from the tree it builds (a manual run on an older tag gets that tag's
    # Hex) and hands it to the script as RELEASE_HEX.
    wf = File.read!(".github/workflows/provenance.yml")
    assert wf =~ ~s|ref="${INPUT_REF:-${GITHUB_SHA}}"|
    assert wf =~ ~s|hex=$(git show "${ref}:tools/hex-version"|
    assert wf =~ ~s|echo "RELEASE_HEX=${hex}" >> "$GITHUB_ENV"|
  end

  # A commit of the tree the gate reads: the index (the one git names, which during a commit's
  # hook is the commit's own) with every tracked file as the working tree has it, written
  # through a copy so neither the index nor the stash list is touched. HEAD when that tree is
  # HEAD's.
  defp tree_commit(dir) do
    copy = Path.join(dir, "index")
    File.cp!(index_file(), copy)

    ident =
      for who <- ["AUTHOR", "COMMITTER"],
          {k, v} <- [{"NAME", "provenance test"}, {"EMAIL", "provenance-test@invalid"}],
          do: {"GIT_#{who}_#{k}", v}

    git = fn args ->
      {out, 0} = System.cmd("git", args, env: [{"GIT_INDEX_FILE", copy} | ident])
      String.trim(out)
    end

    _ = git.(["add", "--update"])
    tree = git.(["write-tree"])

    if tree == git.(["rev-parse", "HEAD^{tree}"]),
      do: "HEAD",
      else: git.(["-c", "commit.gpgSign=false", "commit-tree", tree, "-p", "HEAD", "-m", "tree"])
  end

  defp index_file do
    case System.get_env("GIT_INDEX_FILE") do
      nil ->
        {path, 0} =
          System.cmd("git", ["rev-parse", "--path-format=absolute", "--git-path", "index"])

        String.trim(path)

      set ->
        Path.expand(set)
    end
  end

  defp installed_hex do
    {info, 0} = System.cmd("mix", ["hex.info"], stderr_to_stdout: true)
    [_, version] = Regex.run(~r/^Hex: +([0-9][0-9.]*)/m, info)
    version
  end
end
