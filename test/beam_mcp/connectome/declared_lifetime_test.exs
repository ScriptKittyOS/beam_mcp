# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Connectome.DeclaredLifetimeTest do
  @moduledoc """
  The `:xref` server a declared build starts does not outlive the process that asked for the
  build, however that process ends.

  Until 1.0.2 the server was stopped in the build's `after`. An `after` does not run in a
  process that is killed, and a request process is killed whenever its client goes away
  mid-request (a Bandit HTTP/2 stream process does not trap exits). Each such request left a
  server holding the scope's call graph for the life of the VM: 300 aborted reads left 299
  servers and 330 MiB (measured on 1.0.1).

  Not async: the tests count every `:xref` server in the VM.
  """
  use ExUnit.Case, async: false

  alias BeamMCP.Connectome.Declared
  alias BeamMCP.Fixture.Declared, as: Fx

  @opts [server: "fx", modules: [Fx.Alpha, Fx.Beta, Fx.Gamma, Fx.Dyn]]

  defp xref_servers do
    for pid <- Process.list(),
        {:dictionary, dict} <- [Process.info(pid, :dictionary)],
        Keyword.get(dict, :"$initial_call") == {:xref, :init, 1},
        do: pid
  end

  defp eventually(fun, tries \\ 600) do
    Enum.any?(1..tries, fn _ ->
      fun.() or
        (
          Process.sleep(5)
          false
        )
    end)
  end

  defp settled(before) do
    assert eventually(fn -> xref_servers() -- before == [] end),
           "#{length(xref_servers() -- before)} :xref server(s) outlived the process that asked for the build"
  end

  test "a build whose calling process is killed while it runs leaves no :xref server" do
    before = xref_servers()

    for _ <- 1..5 do
      seen = xref_servers()
      # The whole package is a scope large enough to still be building when the kill lands.
      pid = spawn(fn -> Declared.build(server: "fx", apps: [:beam_mcp]) end)
      assert eventually(fn -> xref_servers() -- seen != [] end), "the build never started"
      Process.exit(pid, :kill)
      assert eventually(fn -> not Process.alive?(pid) end)
    end

    settled(before)
  end

  test "a kill at any instant of the build's start leaves no :xref server" do
    before = xref_servers()

    # The kill is sent after 0 to 199 spins of a busy loop, so across the runs it lands before
    # the server is started, between its start and the first call to it, and during the build.
    for spins <- 0..199 do
      pid = spawn(fn -> Declared.build(@opts) end)
      Enum.each(1..(spins * 50)//1, fn _ -> :ok end)
      Process.exit(pid, :kill)
    end

    settled(before)
  end

  test "a caller that traps exits finds nothing in its mailbox after a build" do
    before = xref_servers()
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        result = Declared.build(@opts)
        # The server's end, were it linked to this process, would arrive after the build.
        Process.sleep(50)
        {:messages, left} = Process.info(self(), :messages)
        send(parent, {:built, match?({:ok, _}, result), left})
      end)

    assert_receive {:built, true, []}, 30_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    settled(before)
  end

  test "a build that returns, and one that is refused, leave no :xref server and no other process" do
    before = xref_servers()
    processes = length(Process.list())

    assert {:ok, _} = Declared.build(@opts)
    assert {:error, _} = Declared.build(server: "fx", modules: [Fx.Alpha], level: :nonsense)
    assert {:ok, _} = Declared.build(@opts)

    settled(before)
    assert eventually(fn -> length(Process.list()) <= processes end)
  end

  test "the :xref server dying under a build ends the build in its caller, and only there" do
    before = xref_servers()
    parent = self()

    # The build takes tens of milliseconds (45 ms measured for this application), and the kill
    # has to land inside it. The server is killed in the same look that finds it; an attempt
    # whose build finished first proves nothing either way and is made again. (This test once
    # looked twice, and failed in a full run when the build ended between the two looks.)
    attempt = fn ->
      {pid, ref} =
        spawn_monitor(fn ->
          outcome =
            try do
              {:returned, Declared.build(server: "fx", apps: [:beam_mcp])}
            catch
              :exit, reason -> {:exit, reason}
            end

          send(parent, {:outcome, self(), outcome})
        end)

      eventually(fn ->
        case xref_servers() -- before do
          [server | _] -> Process.exit(server, :kill)
          [] -> not Process.alive?(pid)
        end
      end)

      # Whichever way it went, the caller reached its next line and ended on its own: it is
      # not taken down by a link.
      assert_receive {:outcome, ^pid, outcome}, 30_000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      outcome
    end

    exit_reason =
      Enum.find_value(1..50, fn _ ->
        case attempt.() do
          {:exit, reason} -> reason
          {:returned, {:ok, _graph}} -> nil
        end
      end)

    # The caller sees an ordinary exit from its own call, which a transport answers as a fault.
    assert {reason, _call} = exit_reason, "no kill landed inside a build in 50 attempts"
    assert reason in [:killed, :noproc]
    settled(before)
  end
end
