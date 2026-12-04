# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.OTPFloorTest do
  @moduledoc """
  The OTP floor is enforced at compile time, in `mix.exs`, because Mix has no key for a minimum
  OTP the way it has `elixir:` for Elixir. `BeamMCP.MixProject.check_otp!/1` is the guard's pure
  half: it takes the release string `:erlang.system_info(:otp_release)` returns and raises, with
  a named message, below the floor. `project/0` calls it with the running release, so a
  below-floor build fails to compile.

  This file demonstrates the raise and its message on this OTP (a synthetic below-floor string),
  and pins the floor number and the reason equal across `mix.exs` and the README. It does NOT
  compile the package under a real below-floor OTP: none is installed here; 023's CI matrix
  floor leg runs the package on the floor release itself, and a real below-floor compile is
  named as a gap in the slice record.
  """
  use ExUnit.Case, async: true

  @floor 28

  test "the floor is #{@floor}, and check_otp!/1 accepts it and every release above it" do
    assert BeamMCP.MixProject.otp_floor() == @floor
    assert BeamMCP.MixProject.check_otp!("#{@floor}") == :ok
    assert BeamMCP.MixProject.check_otp!("#{@floor + 1}") == :ok
    assert BeamMCP.MixProject.check_otp!("30") == :ok
  end

  test "a below-floor release raises with a message that names the floor, the version found, and why" do
    e = assert_raise Mix.Error, fn -> BeamMCP.MixProject.check_otp!("27") end

    # The floor, and the version actually found.
    assert e.message =~ "#{@floor}"
    assert e.message =~ "found OTP 27"

    # The reason, not just the number. Until 1.1.0 it was the trace sessions the tracer runs
    # in, added in OTP 27.0; from 1.1.0 it is the two faults OTP 27 has (stdin not byte-exact
    # in line mode, PCRE 8's uncounted match), which the message names, with the trace
    # sessions kept as the lower requirement. And 28 is the oldest release the project
    # supports -- the CI matrix's floor leg runs the suite on it. A floor without a reason
    # gets moved by the next person who finds it inconvenient.
    assert e.message =~ "byte-exact"
    assert e.message =~ "PCRE 8"
    assert e.message =~ "trace sessions"
    assert e.message =~ "oldest release this project supports"
    assert e.message =~ "The suite runs on OTP 28 and 29 in CI"
  end

  test "the running OTP is at or above the floor (this build compiled, so the guard passed)" do
    running = List.to_integer(:erlang.system_info(:otp_release))
    assert running >= @floor
    assert BeamMCP.MixProject.check_otp!(:erlang.system_info(:otp_release)) == :ok
  end

  test "mix.exs and the README name the same floor and the same reason, so neither drifts" do
    mix = File.read!("mix.exs")
    readme = File.read!("README.md")

    # The floor integer is one number, in the attribute and in the README prose.
    assert mix =~ "@otp_floor #{@floor}"
    assert readme =~ "OTP #{@floor}"

    # And the guard is wired into project/0 against the running release: pinned by source,
    # because no below-floor OTP is installed here to fail a real compile (named as a gap in
    # the slice record; 023's CI floor leg compiles on the floor release itself).
    assert mix =~ "check_otp!(:erlang.system_info(:otp_release))"

    # The reason travels with it: the two OTP 27 faults, and the trace sessions' version.
    for text <- [mix, readme] do
      assert text =~ "byte-exact"
      assert text =~ "PCRE 8"
      assert text =~ "trace sessions"
      assert text =~ "27.0"
    end

    # The Elixir half of the pair is one number too: the `elixir:` requirement Mix reads and the
    # README's "Elixir X.Y or newer" name the same minimum, so a bump of one cannot leave the
    # other stale. 1.18.4 is the oldest Elixir with a build for OTP 28, which is what makes the
    # pair coherent; the floor above is what makes it necessary. The requirement's lower bound
    # is its `>=` term, and the whole requirement admits that version and refuses the one before.
    requirement = Keyword.fetch!(BeamMCP.MixProject.project(), :elixir)
    [elixir_min] = Regex.run(~r/>= (\d+\.\d+\.\d+)/, requirement, capture: :all_but_first)
    assert readme =~ "Elixir #{elixir_min} or newer"
    assert Version.match?(elixir_min, requirement)
    refute Version.match?("1.18.3", requirement)
    refute Version.match?("1.17.3", requirement)
    assert Version.match?("1.20.4", requirement)
  end
end
