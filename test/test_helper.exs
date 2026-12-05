# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

# A git hook's environment, or a rebase's, names a repository: GIT_DIR, GIT_INDEX_FILE and the
# rest of what `git rev-parse --local-env-vars` lists. Inherited, it sends every git command a
# test runs for a repository of its own to that one instead (measured: the installed pre-commit
# runs the gate, and a commit made in a worktree had the suite's fixtures commit, tag and write
# config in the clone; tools/probe_git_env.sh plants it). GIT_AUTHOR_* and GIT_COMMITTER_* go
# too: they override the identity a fixture sets. Cleared before anything else runs.
{local_vars, 0} = System.cmd("git", ["rev-parse", "--local-env-vars"], env: [{"GIT_DIR", nil}])

for var <-
      String.split(local_vars) ++
        ~w(GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE),
    do: System.delete_env(var)

# The one way a test makes a scratch directory (G-210; the gate's scratch step holds every test
# under test/ to it). A name under the shared temporary directory that another account can
# guess, made by a call that accepts a directory already there, hands that account the test's
# files and anything the test then runs from them. Here the name carries 128 random bits; the
# directory is made by mkdir(2), which fails if anything is already at the name and does not
# follow a symbolic link left there; it is owner-only before anything is written into it; and
# what is at the name afterwards must be that directory, not a link. The caller removes it.
defmodule BeamMCP.TestTmp do
  @moduledoc false

  def dir!(label) when is_binary(label) do
    unless label =~ ~r/\A[a-z0-9_-]{1,40}\z/, do: raise(ArgumentError, "label: #{inspect(label)}")
    random = Base.encode32(:crypto.strong_rand_bytes(16), case: :lower, padding: false)
    path = Path.join(System.tmp_dir!(), label <> "-" <> random)

    case File.mkdir(path) do
      :ok -> :ok
      {:error, reason} -> raise "scratch directory #{path}: #{:file.format_error(reason)}"
    end

    File.chmod!(path, 0o700)
    %File.Stat{type: :directory, mode: mode} = File.lstat!(path)

    if Bitwise.band(mode, 0o077) != 0,
      do: raise("scratch directory #{path}: mode #{inspect(mode, base: :octal)}")

    path
  end
end

# A hot reload of a module replaces the beam `mix test --cover` instrumented, and cover then
# cannot collect that module at all (measured: `Observed` and `Tracer` vanished from the table
# once the reload tests landed). Under cover those tests are excluded -- the gate runs the
# plain suite, where they run -- so the coverage record keeps the modules they reload.
cover? = Code.ensure_loaded?(:cover) and :cover.modules() != []
# Post-quantum TLS (test/beam_mcp/transport/pq_tls_test.exs) runs for each key-exchange group this
# runtime really completes a TLS 1.3 handshake with, asked by trying one on the loopback: not by
# `:ssl.groups/0`, which in FIPS mode under a provider without ML-KEM (3.1.2) still lists the ML-KEM
# groups, and the handshake then exits (measured 2026-11-30). `:pq_tls` is X25519MLKEM768 (OTP 28
# linked to OpenSSL 3.5 or later, outside FIPS mode: X25519 is not an approved algorithm);
# `:pq_tls_cnsa` is SecP384r1MLKEM1024 and ML-KEM-1024, CNSA 2.0's ML-KEM parameter set, which
# also work in FIPS mode under provider 3.5.9. With PQ_TLS_REQUIRED=cnsa (the FIPS leg's 3.5.9
# rows) or =all (CI's box leg: both, and the OpenSSL command too), a runtime without them is
# refused here, so those legs cannot pass by excluding the tests.
{:ok, _} = Application.ensure_all_started(:ssl)
pq_works = &BeamMCP.Test.PQTLS.handshake?/1
pq_tls? = pq_works.([:x25519mlkem768])
pq_tls_cnsa? = pq_works.([:secp384r1mlkem1024]) and pq_works.([:mlkem1024])
# `:pq_tls_mldsa`: an ML-DSA-87 certificate chain as the only signature, ML-KEM-1024 as the only
# group: CNSA 2.0's two public-key algorithms in one TLS 1.3 handshake. Required with the CNSA
# groups wherever PQ_TLS_REQUIRED is set: measured on the box leg and the FIPS 3.5.9 rows, not
# assumed.
pq_tls_mldsa? = BeamMCP.Test.PQTLS.handshake?([:mlkem1024], :mldsa87)

pq_required = System.get_env("PQ_TLS_REQUIRED", "")

if pq_required in ["cnsa", "all"] and not pq_tls_cnsa?,
  do:
    raise(
      "PQ_TLS_REQUIRED=#{pq_required} and ML-KEM-1024 does not complete a handshake here: refused"
    )

if pq_required in ["cnsa", "all"] and not pq_tls_mldsa?,
  do:
    raise(
      "PQ_TLS_REQUIRED=#{pq_required} and an ML-DSA-87 certificate does not complete a handshake here: refused"
    )

if pq_required == "all" and not pq_tls?,
  do: raise("PQ_TLS_REQUIRED=all and X25519MLKEM768 does not complete a handshake here: refused")

# The independent check through OpenSSL's own client needs an `openssl` command of 3.5 or later
# (OPENSSL_CLI, or the first `openssl` on the path).
openssl_cli? =
  with path when is_binary(path) <-
         System.get_env("OPENSSL_CLI") || System.find_executable("openssl"),
       {"OpenSSL " <> version, 0} <- System.cmd(path, ["version"], stderr_to_stdout: true),
       [major, minor | _] <-
         version |> String.split([".", " "]) |> Enum.take(2) |> Enum.map(&Integer.parse/1),
       {ma, _} <- major,
       {mi, _} <- minor do
    ma > 3 or (ma == 3 and mi >= 5)
  else
    _ -> false
  end

if pq_required == "all" and not openssl_cli?,
  do: raise("PQ_TLS_REQUIRED=all and no OpenSSL 3.5 or later command is found: refused")

# `:release_signature` (test/beam_mcp/release_signature_tool_test.exs) signs releases with keys
# made in the test and runs tools/release_signature.exs on them, so it needs ML-DSA-87 in this
# runtime's `:crypto` (OTP 28.1 or later on OpenSSL 3.5 or later). Asked by trying a verify,
# not by `:crypto.supports/1`, which leaves mldsa87 out in FIPS mode where it works. Required
# on the box leg with the rest (PQ_TLS_REQUIRED=all), so that leg cannot pass by excluding it.
release_signature? =
  try do
    :crypto.verify(:mldsa87, :none, <<>>, <<0::size(4627)-unit(8)>>, <<0::size(2592)-unit(8)>>) ==
      false
  catch
    _kind, _reason -> false
  end

if pq_required == "all" and not release_signature?,
  do: raise("PQ_TLS_REQUIRED=all and ML-DSA-87 does not verify in :crypto here: refused")

# `:gpg` (the page's tag check, run on tags planted under keys made for the test) needs
# GnuPG and git on the path. Required on the box leg with the rest.
gpg? = System.find_executable("gpg") != nil and System.find_executable("git") != nil

if pq_required == "all" and not gpg?,
  do: raise("PQ_TLS_REQUIRED=all and no gpg command is found: refused")

# `:jq` (the page's blocks, run with the tools they call planted) needs jq on the path,
# as the blocks themselves do. Required on the box leg with the rest.
jq? = System.find_executable("jq") != nil

if pq_required == "all" and not jq?,
  do: raise("PQ_TLS_REQUIRED=all and no jq command is found: refused")

ExUnit.start(
  exclude:
    if(cover?, do: [:hot_reload], else: []) ++
      if(gpg?, do: [], else: [:gpg]) ++
      if(jq?, do: [], else: [:jq]) ++
      if(release_signature?, do: [], else: [:release_signature]) ++
      if(pq_tls?, do: [], else: [:pq_tls]) ++
      if(pq_tls_cnsa?, do: [], else: [:pq_tls_cnsa]) ++
      if(pq_tls_mldsa?, do: [], else: [:pq_tls_mldsa]) ++
      if(openssl_cli?, do: [], else: [:openssl_cli])
)

# The gate's `properties` step runs the property tests alone at a generation count it sets
# through PROPERTY_RUNS (tools/gate.sh); the plain suite keeps StreamData's default of 100.
# Read here rather than from a config file: the package ships no config/, and what this suite
# proves must not depend on a consumer's. A value that is not a positive integer is refused by
# name, not silently taken as the default.
case System.get_env("PROPERTY_RUNS") do
  nil ->
    :ok

  runs ->
    case Integer.parse(runs) do
      {n, ""} when n > 0 -> Application.put_env(:stream_data, :max_runs, n)
      _ -> raise ArgumentError, "PROPERTY_RUNS must be a positive integer, got: #{inspect(runs)}"
    end
end
