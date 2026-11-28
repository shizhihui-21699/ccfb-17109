defmodule Hotpatch.BeamSemanticsTest do
  @moduledoc """
  These tests do not test `hotpatch` code. They test the **BEAM behaviour**
  that every design decision in this library rests on, so that if a future
  OTP changes it we find out here rather than in production.

  Each test builds a module from source without loading it, then loads it and
  a second version explicitly, and observes what happens to a live process.
  """

  use ExUnit.Case, async: false

  alias Hotpatch.FixtureBuilder

  # A session loop whose self-call is a *local* call.
  defp local_loop_source(mod, version) do
    """
    defmodule #{mod} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
        end
      end
      def version(), do: #{version}
    end
    """
  end

  # The same loop with a fully-qualified *tail* self-call.
  defp external_loop_source(mod, version) do
    """
    defmodule #{mod} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); #{mod}.loop(%{st | n: st.n + m}, coord)
        end
      end
      def version(), do: #{version}
    end
    """
  end

  defp load(beam, mod, file), do: :code.load_binary(mod, to_charlist(file), beam)

  test "a local self-call does NOT migrate a process onto new code, ever" do
    mod = HotpatchFixLocal
    {^mod, v1} = FixtureBuilder.build(local_loop_source(mod, 1))
    load(v1, mod, "local_v1.ex")
    pid = mod.start(self())
    assert Process.alive?(pid)

    {^mod, v2} = FixtureBuilder.build(local_loop_source(mod, 2))
    load(v2, mod, "local_v2.ex")

    assert :erlang.check_process_code(pid, mod),
           "process should hold the now-old v1 after v2 is loaded"

    # Deliver plenty of real traffic. Each message is handled and it recurses
    # locally, so it never leaves old code.
    for i <- 1..20 do
      send(pid, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    assert :erlang.check_process_code(pid, mod),
           "a local loop still holds old code after processing traffic"

    refute :code.soft_purge(mod), "soft_purge must refuse to retire code still in use"
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
  end

  test "a fully-qualified TAIL self-call migrates on the next message, losslessly" do
    mod = HotpatchFixExternal
    {^mod, v1} = FixtureBuilder.build(external_loop_source(mod, 1))
    load(v1, mod, "ext_v1.ex")
    pid = mod.start(self())

    {^mod, v2} = FixtureBuilder.build(external_loop_source(mod, 2))
    load(v2, mod, "ext_v2.ex")
    assert :erlang.check_process_code(pid, mod)

    for i <- 1..20 do
      send(pid, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    refute :erlang.check_process_code(pid, mod),
           "an external tail call must move the process onto the current version"

    assert :code.soft_purge(mod), "old code is now free to retire"
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
  end

  test "a non-tail external call in the loop does NOT migrate the process" do
    # A call like `_ = Mod.touch()` returns normally and leaves the frame on
    # the stack; the process stays in old code even though it made a remote
    # call. Only a *tail* remote self-call moves it. This is the reason a
    # "beacon" call sprinkled at the top of a loop does not help.
    mod = HotpatchFixNonTail

    src = fn v ->
      """
      defmodule #{mod} do
        def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
        def loop(st, coord) do
          receive do
            {:sms, m, from} ->
              _ = #{mod}.touch()
              send(from, {:ok, m})
              loop(%{st | n: st.n + m}, coord)
          end
        end
        def touch(), do: :ok
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(src.(1))
    load(v1, mod, "nt_v1.ex")
    pid = mod.start(self())
    {^mod, v2} = FixtureBuilder.build(src.(2))
    load(v2, mod, "nt_v2.ex")

    for i <- 1..5 do
      send(pid, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    assert :erlang.check_process_code(pid, mod),
           "a non-tail external call must not migrate the caller"

    Process.exit(pid, :kill)
  end

  test "loading a THIRD version silently kills processes in the old one" do
    mod = HotpatchFixThird
    {^mod, v1} = FixtureBuilder.build(local_loop_source(mod, 1))
    load(v1, mod, "third_v1.ex")
    pid = mod.start(self())

    {^mod, v2} = FixtureBuilder.build(local_loop_source(mod, 2))
    load(v2, mod, "third_v2.ex")
    assert Process.alive?(pid)
    assert :erlang.check_process_code(pid, mod)

    ref = Process.monitor(pid)
    {^mod, v3} = FixtureBuilder.build(local_loop_source(mod, 3))
    load(v3, mod, "third_v3.ex")

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  test ":code.purge kills the holder AND ignores trap_exit" do
    mod = HotpatchFixPurge

    src = fn v ->
      """
      defmodule #{mod} do
        def start(), do: spawn(fn -> Process.flag(:trap_exit, true); loop() end)
        def loop(), do: (receive do {:m, x} -> loop() end)
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(src.(1))
    load(v1, mod, "purge_v1.ex")
    pid = mod.start()
    {^mod, v2} = FixtureBuilder.build(src.(2))
    load(v2, mod, "purge_v2.ex")

    ref = Process.monitor(pid)
    assert :code.purge(mod)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  test ":code.finish_loading refuses with :not_purged instead of killing" do
    mod = HotpatchFixAtomic
    {^mod, v1} = FixtureBuilder.build(local_loop_source(mod, 1))
    load(v1, mod, "atomic_v1.ex")
    pid = mod.start(self())

    {^mod, v2} = FixtureBuilder.build(local_loop_source(mod, 2))
    assert :ok = Hotpatch.Migrate.atomic_load_binary(mod, v2, "atomic_v2.ex")
    assert :erlang.check_process_code(pid, mod)

    # A third load is refused because the holder still owns v1. Crucially, the
    # process is NOT killed.
    {^mod, v3} = FixtureBuilder.build(local_loop_source(mod, 3))

    assert {:error, [{^mod, :not_purged}]} =
             Hotpatch.Migrate.atomic_load_binary(mod, v3, "atomic_v3.ex")

    assert Process.alive?(pid), "refusal must not kill the holder"

    # And it still serves traffic on the old version.
    send(pid, {:sms, 7, self()})
    assert_receive {:ok, 7}, 500

    Process.exit(pid, :kill)
  end

  @tag :critical
  test "a process on LOCAL old code cannot be migrated by loading an EXTERNAL version" do
    # This is the single most important semantic in the whole library, and the
    # reason "rewrite" is a forward fix rather than a rescue. The process's
    # fate is fixed by the code it is *running*, not by the code loaded later.
    mod = HotpatchFixLocalToExt

    {^mod, v1_local} = FixtureBuilder.build(local_loop_source(mod, 1))
    load(v1_local, mod, "l2e_v1.ex")
    pid = mod.start(self())

    # v2 fixes the loop to use a fully-qualified tail call.
    {^mod, v2_ext} = FixtureBuilder.build(external_loop_source(mod, 2))
    load(v2_ext, mod, "l2e_v2.ex")

    for i <- 1..10 do
      send(pid, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    assert :erlang.check_process_code(pid, mod),
           "loading an external version must NOT rescue a process in local old code"

    Process.exit(pid, :kill)
  end

  @tag :critical
  test "a process started from FIXED code migrates on a later load, losslessly" do
    mod = HotpatchFixFuture

    # Both v1 and v2 already use the qualified form (the "fixed" code).
    {^mod, v1} = FixtureBuilder.build(external_loop_source(mod, 1))
    load(v1, mod, "fut_v1.ex")
    pid = mod.start(self())

    {^mod, v2} = FixtureBuilder.build(external_loop_source(mod, 2))
    load(v2, mod, "fut_v2.ex")
    assert :erlang.check_process_code(pid, mod)

    for i <- 1..50 do
      send(pid, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    refute :erlang.check_process_code(pid, mod), "fixed code migrates on traffic"
    assert :code.soft_purge(mod)
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
  end
end
