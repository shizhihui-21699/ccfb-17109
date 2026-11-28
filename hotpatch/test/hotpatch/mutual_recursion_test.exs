defmodule Hotpatch.MutualRecursionTest do
  @moduledoc """
  A loop split across two mutually-recursive functions calls neither itself
  directly. Naive "is there a local self-call?" detection reports `:noop`
  ("already migrates") — a dangerous false negative. These tests pin that the
  analyzer treats the whole local cycle as unmigratable and rewrites it.
  """
  use ExUnit.Case, async: false

  alias Hotpatch.{Analyze, Rewrite, FixtureBuilder}

  defp src(mod) do
    """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(0, coord) end)
      def loop(n, coord) do
        receive do
          :m -> helper(n + 1, coord)
          {:sms, x, from} -> send(from, {:ok, x}); helper(n, coord)
        end
      end
      def helper(n, coord), do: loop(n, coord)
      def version(), do: 1
    end
    """
  end

  test "mutual recursion is detected as a local cycle, not reported migratable" do
    mod = MutualFixA

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    {^mod, beam} = FixtureBuilder.build(src(mod), "mut_a")
    :code.load_binary(mod, ~c"mut_a.ex", beam)

    {:ok, a} = Analyze.analyze_binary(mod, beam, nil)
    assert "loop/2" in Analyze.stuck_functions(a)
    assert "helper/2" in Analyze.stuck_functions(a)
    assert Analyze.stuck_functions(a) != []
    assert MapSet.member?(a.local_cycles, {:loop, 2})
    assert MapSet.member?(a.local_cycles, {:helper, 2})
  end

  test "rewrite qualifies the mutual calls and verifies" do
    mod = MutualFixB

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    path = FixtureBuilder.source_file(src(mod), "mut_b.ex")
    {^mod, beam} = FixtureBuilder.build(src(mod), "mut_b")
    :code.load_binary(mod, to_charlist(path), beam)

    r = Rewrite.rewrite(mod, path, beam: beam)
    assert r.status == :ok
    assert r.source =~ "__MODULE__.helper("
    assert r.source =~ "__MODULE__.loop("
    assert r.verify.ok
    assert r.verify.still_local == []
  end

  test "the rewritten mutual loop migrates a live process on traffic" do
    mod = MutualFixC

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    path = FixtureBuilder.source_file(src(mod), "mut_c.ex")
    {^mod, v1} = FixtureBuilder.build(src(mod), "mut_c")
    :code.load_binary(mod, to_charlist(path), v1)

    # Start a session from the FIXED code, then load a new version and confirm
    # it migrates on traffic (mutual calls are tail calls, so this works).
    r = Rewrite.rewrite(mod, path, beam: v1)
    {^mod, fixed} = FixtureBuilder.build(r.source, "mut_c_fixed")
    :code.purge(mod)
    :code.load_binary(mod, to_charlist(path), fixed)
    pid = mod.start(self())
    Process.sleep(10)

    {^mod, v3} = FixtureBuilder.build(r.source <> "\n# v3\n", "mut_c_v3")
    :code.load_binary(mod, to_charlist(path), v3)
    assert :erlang.check_process_code(pid, mod)

    for i <- 1..20 do
      send(pid, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    refute :erlang.check_process_code(pid, mod),
           "a mutual loop rewritten to qualified tail calls must migrate"

    assert :code.soft_purge(mod)
    Process.exit(pid, :kill)
  end
end
