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

    dir = Path.join(System.tmp_dir!(), "beam_mcp-step-#{System.unique_integer([:positive])}")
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

    # Every job runs on an image named by version.
    refute wf =~ ~r/^\s+runs-on: [a-z]+-latest$/m
  end

  # Every `run:` of a workflow: a block (`run: |` and the lines indented under it) or one line.
  defp scripts(wf) do
    lines = wf |> String.split("\n") |> Enum.with_index(1)

    lines
    |> Enum.flat_map(fn {line, n} ->
      case Regex.run(~r/^(\s*)(- )?run: (.*)$/, line) do
        [_, indent, dash, "|" <> _] ->
          depth = String.length(indent) + String.length(dash)

          block =
            lines
            |> Enum.drop(n)
            |> Enum.take_while(fn {l, _} ->
              String.trim(l) == "" or
                String.length(l) - String.length(String.trim_leading(l)) > depth
            end)
            |> Enum.map_join("\n", &elem(&1, 0))

          [{block, n}]

        [_, _indent, _dash, one_line] ->
          [{one_line, n}]

        nil ->
          []
      end
    end)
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
    assert check =~ ~s(tools/release_signature.exs verify "${TARBALL}" "signature-${i}.json")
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

    script = File.read!("tools/release_signature.exs")
    assert script =~ ~s(Mix.install([{:beam_mcp_signer, "== 0.5.0"}])

    assert File.read!("tools/release_signature.lock") =~
             ~s("beam_mcp_signer": {:hex, :beam_mcp_signer, "0.5.0")
  end

  test "release-keys/ holds exactly the two release keys, each named by its fingerprint, and the page lists them" do
    page = File.read!("docs/provenance.md")

    keys =
      for path <- Path.wildcard("release-keys/*.pem") do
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
      Path.join(System.tmp_dir!(), "beam_mcp-provenance-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    out = Path.join(dir, "canonical.tar")

    try do
      # HEAD's tree, the way CI and the publisher build it. The lock's dependencies are the
      # tree's own (the script resolves them; here they are already fetched).
      # Under whatever Hex this machine has: the structure is the claim here, and the pin is
      # the next test's. RELEASE_HEX is the script's own override, set to the installed version.
      {log, 0} =
        System.cmd("bash", ["tools/release_tarball.sh", "HEAD", out],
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
      globbed = Enum.map(Mix.Project.config()[:package][:files], &Enum.sort(Path.wildcard(&1)))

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

    out =
      Path.join(System.tmp_dir!(), "beam_mcp-hexpin-#{System.unique_integer([:positive])}.tar")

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

  defp installed_hex do
    {info, 0} = System.cmd("mix", ["hex.info"], stderr_to_stdout: true)
    [_, version] = Regex.run(~r/^Hex: +([0-9][0-9.]*)/m, info)
    version
  end
end
