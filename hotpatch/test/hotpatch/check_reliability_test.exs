defmodule Hotpatch.CheckReliabilityTest do
  @moduledoc "Pins the reliability claims made in Hotpatch.Scan/Detect docs."
  use ExUnit.Case, async: false

  alias Hotpatch.FixtureBuilder

  defp busy_source(mod, v) do
    """
    defmodule #{inspect(mod)} do
      def fork(), do: spawn(fn -> spin(0) end)
      def spin(n) do
        x = n + 1
        if rem(x, 20_000) == 0, do: :erlang.yield()
        spin(x) + 0
      end
      def version(), do: #{v}
    end
    """
  end

  test "check_process_code reliably catches a busy, running holder" do
    mod = CheckFixBusy

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    {^mod, v1} = FixtureBuilder.build(busy_source(mod, 1), "cb1")
    :code.load_binary(mod, ~c"cb1.ex", v1)
    pid = mod.fork()
    Process.sleep(30)
    {^mod, v2} = FixtureBuilder.build(busy_source(mod, 2), "cb2")
    :code.load_binary(mod, ~c"cb2.ex", v2)
    Process.sleep(10)

    results = for _ <- 1..20, do: :erlang.check_process_code(pid, mod)
    assert Enum.all?(results), "a running holder must be reported as holding, every time"
    Process.exit(pid, :kill)
  end

  test "strict_holders tolerates a process that dies mid-sweep" do
    mod = CheckFixDie

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    src = fn v ->
      """
      defmodule #{inspect(mod)} do
        def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
        def loop(st, coord) do
          receive do
            :die -> :ok
            {:m, x} -> loop(%{st | n: st.n + x}, coord)
          end
        end
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(src.(1), "cd1")
    :code.load_binary(mod, ~c"cd1.ex", v1)
    pids = for _ <- 1..5, do: mod.start(self())
    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(src.(2), "cd2")
    :code.load_binary(mod, ~c"cd2.ex", v2)
    Process.sleep(10)

    # Kill some in the background while the sweep runs; it must not crash.
    task =
      Task.async(fn ->
        for p <- Enum.take(pids, 2), do: Process.exit(p, :kill)
      end)

    holders = Hotpatch.Detect.strict_holders(mod)
    Task.await(task, 5_000)

    assert is_list(holders)
    Enum.each(Enum.drop(pids, 2), &Process.exit(&1, :kill))
  end
end
