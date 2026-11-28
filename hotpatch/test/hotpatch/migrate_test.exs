defmodule Hotpatch.MigrateTest do
  use ExUnit.Case, async: false

  alias Hotpatch.{Migrate, Detect, FixtureBuilder}

  defp teardown(mod) do
    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)
  end

  # An *idle* loop with a short receive timeout: it migrates on its own once
  # its self-call is qualified, but stays a holder until then.
  defp idle_loop(mod, v, qualified?) do
    recur = if qualified?, do: "#{inspect(mod)}.loop(st, coord)", else: "loop(st, coord)"

    """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); #{recur}
          _other -> #{recur}
        after
          5_000 -> #{recur}
        end
      end
      def version(), do: #{v}
    end
    """
  end

  test "soft_purge refuses while a holder exists and never kills" do
    mod = MigrateFixA
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(idle_loop(mod, 1, false), "ma1")
    :code.load_binary(mod, ~c"ma1.ex", v1)
    pid = mod.start(self())
    Process.sleep(10)
    {^mod, v2} = FixtureBuilder.build(idle_loop(mod, 2, false), "ma2")
    :code.load_binary(mod, ~c"ma2.ex", v2)

    refute Migrate.soft_purge(mod)
    assert Process.alive?(pid)

    # Hard purge would kill. Prove it only when we mean to.
    ref = Process.monitor(pid)
    assert Migrate.hard_purge(mod)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  test "migrate with a wake message moves nudgeable processes and reports progress" do
    mod = MigrateFixB
    teardown(mod)

    # Processes started from the QUALIFIED form migrate when they re-run (on
    # the 20ms after, or on the wake message). Start them from the qualified
    # version so they are genuinely migratable.
    {^mod, v1} = FixtureBuilder.build(idle_loop(mod, 1, true), "mb1")
    :code.load_binary(mod, ~c"mb1.ex", v1)

    pids =
      for _ <- 1..3,
          do:
            (
              p = mod.start(self())
              p
            )

    Process.sleep(10)

    {^mod, v2} = FixtureBuilder.build(idle_loop(mod, 2, true), "mb2")
    :code.load_binary(mod, ~c"mb2.ex", v2)
    Process.sleep(5)

    assert length(Detect.strict_holders(mod)) >= 3

    result =
      Migrate.migrate(mod,
        batch_size: 2,
        settle_ms: 100,
        wake: Migrate.wake_message({:noop, :wake})
      )

    assert result.migrated >= 3
    assert result.purged == {:not_attempted, :not_requested}
    assert Enum.all?(pids, &Process.alive?/1)
    Enum.each(pids, &Process.exit(&1, :kill))
  end

  test "stuck local loops are not migrated by a synthetic wake, and we say so" do
    mod = MigrateFixC
    teardown(mod)

    stuck_src = fn v ->
      """
      defmodule #{inspect(mod)} do
        def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
        def loop(st, coord) do
          receive do
            {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
          end
        end
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(stuck_src.(1), "mc1")
    :code.load_binary(mod, ~c"mc1.ex", v1)
    pid = mod.start(self())
    Process.sleep(10)
    {^mod, v2} = FixtureBuilder.build(stuck_src.(2), "mc2")
    :code.load_binary(mod, ~c"mc2.ex", v2)
    Process.sleep(5)

    result = Migrate.migrate(mod, settle_ms: 50, wake: Migrate.wake_message(:wake))

    assert pid in result.still_holding
    assert result.migrated == 0
    assert result.stopped_early == :no_progress
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
  end

  test "preload_check refuses with holders and passes when clean" do
    mod = MigrateFixD
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(idle_loop(mod, 1, false), "md1")
    :code.load_binary(mod, ~c"md1.ex", v1)
    pid = mod.start(self())
    Process.sleep(10)

    # No old version yet: safe.
    assert Migrate.preload_check(mod) == :safe_to_load

    {^mod, v2} = FixtureBuilder.build(idle_loop(mod, 2, false), "md2")
    :code.load_binary(mod, ~c"md2.ex", v2)
    Process.sleep(5)

    assert {:unsafe, holders} = Migrate.preload_check(mod)
    assert Enum.any?(holders, &(&1.pid == pid))
    Process.exit(pid, :kill)
  end

  test "assert_safe_to_load raises UnsafeToLoadError listing holders" do
    mod = MigrateFixE
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(idle_loop(mod, 1, false), "me1")
    :code.load_binary(mod, ~c"me1.ex", v1)
    pid = mod.start(self())
    Process.sleep(10)
    {^mod, v2} = FixtureBuilder.build(idle_loop(mod, 2, false), "me2")
    :code.load_binary(mod, ~c"me2.ex", v2)
    Process.sleep(5)

    err =
      assert_raise Hotpatch.UnsafeToLoadError, fn ->
        Hotpatch.assert_safe_to_load(mod)
      end

    assert err.module == mod
    assert pid in err.holder_pids
    assert err.message =~ "Refusing"
    Process.exit(pid, :kill)
  end
end

defmodule Hotpatch.MigrateNoProgressTest do
  use ExUnit.Case, async: false
  alias Hotpatch.{Migrate, FixtureBuilder}

  test "when a batch makes no progress, untouched later batches are still reported as holding" do
    mod = MigrateFixNoProg

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    stuck_src = fn v ->
      """
      defmodule #{inspect(mod)} do
        def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
        def loop(st, coord) do
          receive do
            {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
          end
        end
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(stuck_src.(1), "np1")
    :code.load_binary(mod, ~c"np1.ex", v1)
    pids = for _ <- 1..5, do: mod.start(self())
    Process.sleep(10)
    {^mod, v2} = FixtureBuilder.build(stuck_src.(2), "np2")
    :code.load_binary(mod, ~c"np2.ex", v2)
    Process.sleep(5)

    # batch_size 2 => 3 batches; the first is stuck, so batches 2 and 3 are
    # never processed but must still be reported as still holding.
    r = Migrate.migrate(mod, batch_size: 2, settle_ms: 10, wake: Migrate.wake_message(:wake))
    assert r.stopped_early == :no_progress
    assert Enum.sort(r.still_holding) == Enum.sort(pids)
    Enum.each(pids, &Process.exit(&1, :kill))
  end
end
